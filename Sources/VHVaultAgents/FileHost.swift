import Foundation
import OSLog
import Synchronization
import VHCore
import VHVault
import VHVaultAccess
import VHVaultEngine
import VLMcp

/// One file tool call's host for vl-mcp's flow (`vl_mcp_host`, design/lite-node.md, "This Mac is a node to AI apps"):
/// the flow is the library's, and this answers its questions from this Mac's own vaults. Made and used on one of the
/// ``BlockingBridge``'s threads for one run, and gone after it.
///
/// - **Vaults**: the held vaults the app has an enabled grant on, by name. Only the one the call names is opened: its
///   engine asked for and its tree read.
/// - **Seeing and permissions**: ``VaultView`` (vl-rbac's tree rules) over the vault's tree as the engine held it when
///   the first question named the vault, and ``AIAppGrants`` at the moment each question is asked.
/// - **Changes** carry what they were decided on (an entry still at its path, a name still free and, for a folder, the
///   change log's position), and the engine refuses them (`changed`) when the tree moved since.
/// - **A vault that can't be read now** ends the call with the engine's refusal (busy, unavailable). **Faults** (the app
///   locked meanwhile, the caller gone, an engine that didn't answer in time) end it as failed; the log holds only which.
final class FileHost {
    let client: AgentClient
    let grants: AIAppGrants
    let vaults: [HeldVault]
    let source: any AgentVaultSource
    let trees: TreeCache
    let isPaused: @Sendable () -> Bool
    let blocking: BlockingRun
    /// What a callback hands back, kept until the next one.
    private let answers = CArena()
    private var opened: [String: Opened] = [:]
    /// Why the run ended early, if it did.
    private(set) var fault: Fault?

    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "ai-tools")

    struct Opened {
        var engine: any VaultEngineAccess
        var view: VaultView
    }

    enum Fault: Error, Equatable {
        case paused, stopped
        /// The call's answer: why the question can't be answered.
        case refused(vl_mcp_refusal)
        /// Something that should be there can't be read.
        static var unreadable: Fault { .refused(FileHost.failed) }
    }

    init(client: AgentClient, grants: AIAppGrants, vaults: [HeldVault], source: any AgentVaultSource,
         trees: TreeCache, isPaused: @escaping @Sendable () -> Bool, blocking: BlockingRun) {
        self.client = client
        self.grants = grants
        self.vaults = vaults
        self.source = source
        self.trees = trees
        self.isPaused = isPaused
        self.blocking = blocking
    }

    /// Runs `prepared` on this host.
    func run(_ prepared: PreparedFileCall) -> FileRunResult {
        var host = vl_mcp_host()
        host.context = Unmanaged.passUnretained(self).toOpaque()
        host.vaults = { c, out, n in answering(c) { h throws(FileHost.Fault) in try h.vaults(out!, n!) } }
        host.open = { c, v in answering(c) { h throws(FileHost.Fault) in _ = try h.open(v!) } }
        host.visible = { c, v, p, found, out in answering(c) { h throws(FileHost.Fault) in try h.visible(v!, p, found!, out!) } }
        host.children = { c, v, f, out, n in answering(c) { h throws(FileHost.Fault) in try h.children(v!, f!, out!, n!) } }
        host.has_any_child = { c, v, f, out in answering(c) { h throws(FileHost.Fault) in try h.hasAnyChild(v!, f!, out!) } }
        host.allowed = { c, v, a, p, e, k, out in answering(c) { h throws(FileHost.Fault) in h.allowed(v!, a, p, e, k, out!) } }
        host.may_know_absent = { c, v, p, out in answering(c) { h throws(FileHost.Fault) in try h.mayKnowAbsent(v!, p, out!) } }
        host.read = { c, v, f, o, l, out in answering(c) { h throws(FileHost.Fault) in try h.read(v!, f!, o, l, out!) } }
        host.create = { c, v, p, d, out in answering(c) { h throws(FileHost.Fault) in try h.create(v!, p, d, out!) } }
        host.replace = { c, v, f, ver, d, out in answering(c) { h throws(FileHost.Fault) in try h.replace(v!, f!, ver, d, out!) } }
        host.mkdir = { c, v, p, out in answering(c) { h throws(FileHost.Fault) in try h.mkdir(v!, p, out!) } }
        host.copy = { c, v, s, to, out in answering(c) { h throws(FileHost.Fault) in try h.transfer(.copy, v!, s!, to, out!) } }
        host.rename = { c, v, s, to, out in answering(c) { h throws(FileHost.Fault) in try h.transfer(.rename, v!, s!, to, out!) } }
        host.move = { c, v, s, to, out in answering(c) { h throws(FileHost.Fault) in try h.transfer(.move, v!, s!, to, out!) } }
        host.remove = { c, v, e, r, out in answering(c) { h throws(FileHost.Fault) in try h.remove(v!, e!, r, out!) } }
        return withExtendedLifetime(self) { VLMcpFileTools.run(prepared, on: &host) }
    }

    /// One callback: nothing once the app is locked or the run stopped; the previous answer's memory released first.
    /// 0 when it answered, else the refusal that ends the call, or -1 for a fault.
    fileprivate func answer(_ body: (FileHost) throws(Fault) -> Void) -> Int32 {
        answers.reset()
        do throws(Fault) {
            if fault != nil { throw .stopped }
            if isPaused() { throw .paused }
            if blocking.stopped != nil { throw .stopped }
            try body(self)
            return 0
        } catch {
            if fault == nil { fault = error }
            return if case .refused(let refusal) = error { Int32(refusal) } else { -1 }
        }
    }

    // MARK: vaults and the tree

    private func vaults(_ out: UnsafeMutablePointer<UnsafePointer<vl_mcp_vault>?>,
                        _ n: UnsafeMutablePointer<Int>) throws(Fault) {
        let list = vaults.map { held in
            var v = vl_mcp_vault()
            v.uid = answers.text(held.uid)
            v.name = answers.text(held.name)
            return v
        }
        out.pointee = answers.array(list)
        n.pointee = list.count
    }

    /// The vault the call names, its engine and its tree: opened by the flow's first question about it, kept for the rest.
    private func open(_ vault: UnsafePointer<vl_mcp_vault>) throws(Fault) -> Opened {
        let uid = vault.pointee.uid.string
        if let known = opened[uid] { return known }
        let source = source, trees = trees
        guard let found = blocking.wait({ await source.engine(for: uid) }) else { throw .stopped }
        guard case .ready(let engine) = found else { throw .refused(Self.unavailable) }
        guard let read = blocking.wait({ await trees.current(uid, engine) }) else { throw .stopped }
        guard case .success(let cached) = read else {
            if case .failure(let failure) = read {
                Self.log.error("a vault's tree couldn't be read: \(failure.kind, privacy: .public)")
                throw .refused(Self.refusal(failure))
            }
            throw .unreadable
        }
        let made = Opened(engine: engine, view: VaultView(client: client, vault: uid, grants: grants, tree: cached.tree,
                                                          position: cached.position))
        opened[uid] = made
        return made
    }

    private func item(_ entry: UnsafePointer<vl_mcp_entry>, in view: VaultView) throws(Fault) -> DesktopVaultTree.Item {
        guard let item = view.tree.item(entry.pointee.id.string) else { throw .unreadable }
        return item
    }

    private func visible(_ vault: UnsafePointer<vl_mcp_vault>, _ path: vl_mcp_text, _ found: UnsafeMutablePointer<Bool>,
                         _ out: UnsafeMutablePointer<vl_mcp_entry>) throws(Fault) {
        let view = try open(vault).view
        guard let item = try view.visible(path.string) else { return }
        found.pointee = true
        out.pointee = entry(item, view)
    }

    private func children(_ vault: UnsafePointer<vl_mcp_vault>, _ folder: UnsafePointer<vl_mcp_entry>,
                          _ out: UnsafeMutablePointer<UnsafePointer<vl_mcp_entry>?>,
                          _ n: UnsafeMutablePointer<Int>) throws(Fault) {
        let view = try open(vault).view
        var seen: [vl_mcp_entry] = []
        for c in view.tree.children(of: try item(folder, in: view).uid)
        where try view.sees(c) {
            seen.append(entry(c, view))
        }
        out.pointee = answers.array(seen)
        n.pointee = seen.count
    }

    private func hasAnyChild(_ vault: UnsafePointer<vl_mcp_vault>, _ folder: UnsafePointer<vl_mcp_entry>,
                             _ out: UnsafeMutablePointer<Bool>) throws(Fault) {
        let view = try open(vault).view
        out.pointee = !view.tree.children(of: try item(folder, in: view).uid).isEmpty
    }

    private func allowed(_ vault: UnsafePointer<vl_mcp_vault>, _ action: vl_mcp_action, _ path: vl_mcp_text, _ exists: Bool,
                         _ kind: vl_mcp_kind, _ out: UnsafeMutablePointer<Bool>) {
        let asked: VaultAction? = switch Int(action) {
        case VL_MCP_ACTION_LIST: .list
        case VL_MCP_ACTION_READ: .download
        case VL_MCP_ACTION_WRITE: .upload
        case VL_MCP_ACTION_OVERWRITE: .overwrite
        case VL_MCP_ACTION_TOUCH: .touch
        case VL_MCP_ACTION_COPY: .copy
        case VL_MCP_ACTION_MOVE: .move
        case VL_MCP_ACTION_RENAME: .rename
        case VL_MCP_ACTION_DELETE: .delete
        default: nil
        }
        guard let asked else { return }  // refused
        out.pointee = grants.decide(client, asked, in: vault.pointee.uid.string, path: path.string, exists: exists,
                                    isDirectory: kind == vl_mcp_kind(VL_MCP_KIND_FOLDER)).allowed
    }

    private func mayKnowAbsent(_ vault: UnsafePointer<vl_mcp_vault>, _ path: vl_mcp_text,
                               _ out: UnsafeMutablePointer<Bool>) throws(Fault) {
        let view = try open(vault).view
        out.pointee = try view.mayKnowAbsent(path.string)
    }

    // MARK: reading and changing

    private func read(_ vault: UnsafePointer<vl_mcp_vault>, _ file: UnsafePointer<vl_mcp_entry>, _ offset: UInt64,
                      _ length: UInt64, _ out: UnsafeMutablePointer<vl_mcp_read_answer>) throws(Fault) {
        let (engine, view) = try open(vault).pair
        let item = try item(file, in: view)
        let size = item.size ?? 0
        guard offset < size else {
            out.pointee.size = size
            out.pointee.version = answers.text(item.generation ?? "")
            return
        }
        // Authenticated by the engine as it decrypts: never a byte it can't vouch for.
        switch try perform(engine, .read(uid: item.uid, offset: offset, length: min(length, size - offset),
                                         expect: [place(view, item)])) {
        case .success(.content(let e, let data)):
            out.pointee.bytes = answers.bytes(data)
            out.pointee.size = e.size ?? size
            out.pointee.version = answers.text(e.generation ?? "")
        case .success: out.pointee.refusal = Self.changed
        case .failure(let failure): out.pointee.refusal = Self.refusal(failure)
        }
    }

    /// Where a new entry at `path` goes: its folder (seen or not) and its name; nil when that folder isn't there.
    private func slot(_ view: VaultView, _ path: String) -> (folder: DesktopVaultTree.Item, name: String)? {
        guard let cut = path.lastIndex(of: "/") else { return nil }
        let folderPath = cut == path.startIndex ? "/" : String(path[..<cut])
        guard let folder = view.item(at: folderPath), folder.isDirectory else { return nil }
        return (folder, String(path[path.index(after: cut)...]))
    }

    private func create(_ vault: UnsafePointer<vl_mcp_vault>, _ path: vl_mcp_text, _ data: vl_mcp_text,
                        _ out: UnsafeMutablePointer<vl_mcp_change>) throws(Fault) {
        let (engine, view) = try open(vault).pair
        guard let (folder, name) = slot(view, path.string) else { return out.pointee.refusal = Self.notFound }
        if view.child(folder, named: name) != nil { return out.pointee.refusal = Self.exists }
        let target = Self.join(view.path(folder), name)
        settle(out, try perform(engine, .write(parent: folder.uid, name: name, replacing: nil, expectedGeneration: nil,
                                               data: data.bytes, expect: [place(view, folder)],
                                               free: [EngineName(parent: folder.uid, name: name)])), path: target)
    }

    private func replace(_ vault: UnsafePointer<vl_mcp_vault>, _ file: UnsafePointer<vl_mcp_entry>, _ version: vl_mcp_text,
                         _ data: vl_mcp_text, _ out: UnsafeMutablePointer<vl_mcp_change>) throws(Fault) {
        let (engine, view) = try open(vault).pair
        let item = try item(file, in: view)
        // The engine keeps both sides of a write that meets another edit: the flow compared the version first, so only
        // a race in the last moment leaves a conflict copy, never a lost file.
        settle(out, try perform(engine, .write(parent: nil, name: nil, replacing: item.uid,
                                               expectedGeneration: version.string, data: data.bytes,
                                               expect: [place(view, item)], free: [])),
               path: view.path(item))
    }

    private func mkdir(_ vault: UnsafePointer<vl_mcp_vault>, _ path: vl_mcp_text,
                       _ out: UnsafeMutablePointer<vl_mcp_change>) throws(Fault) {
        let (engine, view) = try open(vault).pair
        guard let (folder, name) = slot(view, path.string) else { return out.pointee.refusal = Self.notFound }
        if view.child(folder, named: name) != nil { return out.pointee.refusal = Self.exists }
        settle(out, try perform(engine, .mkdir(parent: folder.uid, name: name, expect: [place(view, folder)],
                                               free: [EngineName(parent: folder.uid, name: name)])),
               path: Self.join(view.path(folder), name))
    }

    /// A copy, a rename within the entry's folder or a move into another, with everything in it: vl-rbac's rule for it
    /// first, then the engine's request. The engine has no copy of its own: each file is read and written again,
    /// folder by folder (``copyAll(_:_:into:at:stop:)``).
    private func transfer(_ change: VaultView.Change, _ vault: UnsafePointer<vl_mcp_vault>,
                          _ source: UnsafePointer<vl_mcp_entry>, _ to: vl_mcp_text,
                          _ out: UnsafeMutablePointer<vl_mcp_change>) throws(Fault) {
        let (engine, view) = try open(vault).pair
        let item = try item(source, in: view)
        let dest = to.string
        guard let (folder, name) = slot(view, dest) else { return out.pointee.refusal = Self.notFound }
        if item.isDirectory, view.isWithin(folder, item) { return out.pointee.refusal = Self.intoItself }
        guard item.uid != view.root.uid, try view.may(change, item, to: dest)
        else { return out.pointee.refusal = Self.denied }
        if let existing = view.child(folder, named: name), existing.uid != item.uid {
            return out.pointee.refusal = Self.exists
        }
        let free = [EngineName(parent: folder.uid, name: name)]
        let destPath = Self.join(view.path(folder), name)
        guard change == .copy else {
            let request: EngineRequest = change == .rename
                ? .rename(uid: item.uid, name: name, expect: [place(view, item)], free: free, since: view.since(item))
                : .move(uid: item.uid, parent: folder.uid, name: Self.same(name, item.name) ? nil : name,
                        expect: [place(view, item), place(view, folder)], free: free, since: view.since(item))
            switch try perform(engine, request) {
            case .success:
                var moved = entry(item, view)
                moved.name = answers.text(name)
                moved.path = answers.text(destPath)
                out.pointee.entry = answers.one(moved)
            case .failure(let failure): out.pointee.refusal = Self.refusal(failure)
            }
            return
        }
        let all = [item] + descendants(view, item)
        if all.contains(where: { $0.kind == .symlink }) { return out.pointee.refusal = Self.isLink }
        let steps = all.map { x in
            let top = x.uid == item.uid
            let around = top ? [place(view, folder)] : []
            return CopyStep(uid: x.uid, parent: x.parent ?? "", name: top ? name : x.name, isDirectory: x.isDirectory,
                            expect: x.isDirectory ? around : [place(view, x)] + around)
        }
        let blocking = blocking, isPaused = isPaused
        // One wait for the whole copy: if the run stops meanwhile, the copy stops at its next step on its own, and an
        // unfinished copy still goes to the trash.
        guard let copied = blocking.wait({
            await Self.copyAll(engine, steps, into: folder.uid, at: destPath,
                               stop: { blocking.stopped != nil || isPaused() })
        }) else { throw .stopped }
        switch copied {
        case .done(let e): out.pointee.entry = answers.one(entry(e, path: destPath))
        case .refused(let refusal): out.pointee.refusal = refusal
        }
    }

    private func remove(_ vault: UnsafePointer<vl_mcp_vault>, _ target: UnsafePointer<vl_mcp_entry>, _ recursive: Bool,
                        _ out: UnsafeMutablePointer<vl_mcp_change>) throws(Fault) {
        let (engine, view) = try open(vault).pair
        let item = try item(target, in: view)
        guard item.uid != view.root.uid, try view.may(.delete, item) else {
            return out.pointee.refusal = Self.denied
        }
        if item.isDirectory, !recursive, !view.tree.children(of: item.uid).isEmpty {
            return out.pointee.refusal = Self.notEmpty
        }
        switch try perform(engine, .trash(uid: item.uid, expect: [place(view, item)], since: view.since(item))) {
        case .success: out.pointee.trashed = true
        case .failure(let failure): out.pointee.refusal = Self.refusal(failure)
        }
    }

    // MARK: the copy

    struct CopyStep: Sendable {
        var uid: String
        var parent: String
        var name: String
        var isDirectory: Bool
        var expect: [EnginePlace]
    }

    enum Copied: Sendable {
        case done(VaultEntry)
        case refused(vl_mcp_refusal)
    }

    /// Each step's entry made in its parent's copy, parents first. If one fails or `stop` says so, the unfinished copy
    /// goes to the vault's trash (never purged: someone may have put something in it meanwhile); if even that fails,
    /// the answer is only that it failed.
    static func copyAll(_ engine: any VaultEngineAccess, _ steps: [CopyStep], into folder: String, at path: String,
                        stop: @Sendable () -> Bool) async -> Copied {
        guard let first = steps.first else { return .refused(failed) }
        var made: [String: String] = [first.parent: folder]
        var top: (place: EnginePlace, entry: VaultEntry)?
        var failure: vl_mcp_refusal?
        for step in steps {
            guard !stop(), let parentCopy = made[step.parent] else {
                failure = failed
                break
            }
            let free = [EngineName(parent: parentCopy, name: step.name)]
            let request: EngineRequest = step.isDirectory
                ? .mkdir(parent: parentCopy, name: step.name, expect: step.expect, free: free)
                : .copyFile(uid: step.uid, parent: parentCopy, name: step.name, expect: step.expect, free: free)
            switch await engine.outcome(request) {
            case .success(.entry(let e, _)):
                made[step.uid] = e.uid
                if top == nil { top = (EnginePlace(uid: e.uid, path: path), e) }
            case .success:
                failure = failed
            case .failure(let f):
                failure = refusal(f)
            }
            if failure != nil { break }
        }
        guard let failure else { return top.map { .done($0.entry) } ?? .refused(failed) }
        guard let top else { return .refused(failure) }
        switch await engine.outcome(.trash(uid: top.place.uid, expect: [top.place], since: nil)) {
        case .success: return .refused(failure)
        case .failure:
            log.error("fs_copy: a partial copy couldn't be removed")
            return .refused(failed)
        }
    }

    // MARK: plumbing

    /// The engine's answer to `request`, waited for on this thread.
    private func perform(_ engine: any VaultEngineAccess, _ request: EngineRequest)
        throws(Fault) -> Result<EngineAnswer, EngineOpFailure>
    {
        guard let answer = blocking.wait({ await engine.outcome(request) }) else { throw .stopped }
        return answer
    }

    /// A change's answer: the entry made, or why not.
    private func settle(_ out: UnsafeMutablePointer<vl_mcp_change>, _ answer: Result<EngineAnswer, EngineOpFailure>,
                        path: String) {
        switch answer {
        case .success(.entry(let e, _)): out.pointee.entry = answers.one(entry(e, path: path))
        case .success: break
        case .failure(let failure): out.pointee.refusal = Self.refusal(failure)
        }
    }

    private func place(_ view: VaultView, _ item: DesktopVaultTree.Item) -> EnginePlace {
        EnginePlace(uid: item.uid, path: view.path(item))
    }

    /// Everything below `item`, parents before their children.
    private func descendants(_ view: VaultView, _ item: DesktopVaultTree.Item) -> [DesktopVaultTree.Item] {
        var out: [DesktopVaultTree.Item] = []
        var next = 0
        var queue = [item]
        while next < queue.count {
            let folder = queue[next]
            next += 1
            guard folder.isDirectory else { continue }
            for c in view.tree.children(of: folder.uid) {
                out.append(c)
                queue.append(c)
            }
        }
        return out
    }

    private func entry(_ item: DesktopVaultTree.Item, _ view: VaultView) -> vl_mcp_entry {
        var e = vl_mcp_entry()
        e.name = answers.text(item.uid == view.root.uid ? "" : item.name)
        e.path = answers.text(view.path(item))
        e.kind = Self.kind(item.kind)
        e.has_size = item.size != nil
        e.size = item.size ?? 0
        if let modified = item.modified {
            e.has_modified = true
            e.modified = Int64(modified.timeIntervalSince1970)
        }
        e.version = answers.text(item.kind == .file ? item.generation ?? "" : "")
        e.id = answers.text(item.uid)
        return e
    }

    private func entry(_ v: VaultEntry, path: String) -> vl_mcp_entry {
        var e = vl_mcp_entry()
        e.name = answers.text(v.name)
        e.path = answers.text(path)
        e.kind = Self.kind(v.kind)
        e.has_size = v.kind != .directory && v.size != nil
        e.size = v.size ?? 0
        if let modified = v.mtime.flatMap({ try? Date($0, strategy: .iso8601) }) {
            e.has_modified = true
            e.modified = Int64(modified.timeIntervalSince1970)
        }
        e.version = answers.text(v.kind == .file ? v.generation ?? "" : "")
        e.id = answers.text(v.uid)
        return e
    }

    static func kind(_ kind: EntryKind) -> vl_mcp_kind {
        switch kind {
        case .directory: vl_mcp_kind(VL_MCP_KIND_FOLDER)
        case .symlink: vl_mcp_kind(VL_MCP_KIND_LINK)
        default: vl_mcp_kind(VL_MCP_KIND_FILE)
        }
    }

    static func join(_ folder: String, _ name: String) -> String { folder == "/" ? "/" + name : folder + "/" + name }

    static func same(_ a: String, _ b: String) -> Bool {
        a == b || a.precomposedStringWithCanonicalMapping == b.precomposedStringWithCanonicalMapping
    }

    /// An engine failure as the app is told it: its kind, never the engine's words.
    static func refusal(_ failure: EngineOpFailure) -> vl_mcp_refusal {
        switch failure {
        case .changed: return changed
        case .unavailable: return unavailable
        case .engine(let status, let name):
            switch status {
            case VaultStatus.nameExists: return exists
            case VaultStatus.notFound: return notFound
            case VaultStatus.notADirectory: return vl_mcp_refusal(VL_MCP_REFUSAL_NOT_FOLDER)
            case VaultStatus.invalidMove: return intoItself
            case VaultStatus.writerFloor, VaultStatus.applyStopped, VaultStatus.keyNotAdded:
                return vl_mcp_refusal(VL_MCP_REFUSAL_READ_ONLY)
            case VaultStatus.busy: return vl_mcp_refusal(VL_MCP_REFUSAL_BUSY)
            default:
                log.error("engine refused: \(name, privacy: .public)")
                return failed
            }
        }
    }

    static let changed = vl_mcp_refusal(VL_MCP_REFUSAL_CHANGED)
    static let unavailable = vl_mcp_refusal(VL_MCP_REFUSAL_UNAVAILABLE)
    static let notFound = vl_mcp_refusal(VL_MCP_REFUSAL_NOT_FOUND)
    static let exists = vl_mcp_refusal(VL_MCP_REFUSAL_EXISTS)
    static let denied = vl_mcp_refusal(VL_MCP_REFUSAL_DENIED)
    static let notEmpty = vl_mcp_refusal(VL_MCP_REFUSAL_NOT_EMPTY)
    static let intoItself = vl_mcp_refusal(VL_MCP_REFUSAL_INTO_ITSELF)
    static let isLink = vl_mcp_refusal(VL_MCP_REFUSAL_IS_LINK)
    static let failed = vl_mcp_refusal(VL_MCP_REFUSAL_FAILED)
}

/// A callback of `vl_mcp_host` answered by the host its context is.
private func answering(_ context: UnsafeMutableRawPointer?, _ body: (FileHost) throws(FileHost.Fault) -> Void) -> Int32 {
    Unmanaged<FileHost>.fromOpaque(context!).takeUnretainedValue().answer(body)
}

extension FileHost.Opened {
    var pair: (any VaultEngineAccess, VaultView) { (engine, view) }
}

/// Each vault's tree as the engine last held it: read again only when the change log moved.
final class TreeCache: Sendable {
    struct Cached: Sendable {
        var position: EnginePosition
        var tree: DesktopVaultTree
    }

    private let trees = Mutex<[String: Cached]>([:])

    func current(_ uid: String, _ engine: any VaultEngineAccess) async -> Result<Cached, EngineOpFailure> {
        do throws(EngineOpFailure) {
            guard case .position(let generation, let revision) = try await engine.perform(.position) else {
                return .failure(.unavailable("This vault can't be read now."))
            }
            let position = EnginePosition(generation: generation, revision: revision)
            if let cached = trees.withLock({ $0[uid] }), cached.position == position { return .success(cached) }
            guard case .entries(let root, let entries, let g, let r) = try await engine.perform(.snapshot) else {
                return .failure(.unavailable("This vault can't be read now."))
            }
            let read = Cached(position: EnginePosition(generation: g, revision: r),
                              tree: DesktopVaultTree(rootUID: root, entries: entries))
            trees.withLock { $0[uid] = read }
            return .success(read)
        } catch {
            return .failure(error)
        }
    }
}

extension VaultEngineAccess {
    /// `perform`'s answer or failure, as a value.
    func outcome(_ request: EngineRequest) async -> Result<EngineAnswer, EngineOpFailure> {
        do throws(EngineOpFailure) { return .success(try await perform(request)) } catch { return .failure(error) }
    }
}

extension EngineOpFailure {
    /// Which kind of failure, for the log: never the engine's words.
    var kind: String {
        switch self {
        case .changed: "changed"
        case .engine(_, let name): name
        case .unavailable: "unavailable"
        }
    }
}
