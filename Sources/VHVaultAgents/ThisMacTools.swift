import Foundation
public import VHAgentWire
public import VHCore
public import VHVaultAccess
import OSLog
import Synchronization
import VHVault
import VHVaultEngine

/// The app's answer to the bridge (design/lite-node.md, "This Mac is a node to AI apps"): this Mac's own vaults as one
/// more node's tools, each request decided by ``AIAppGrants`` on the resolved target right before the engine acts.
///
/// - **One app, its grants.** The request names its AI app (`--client`); an unknown one gets nothing. A vault the app
///   has no enabled grant on doesn't exist for it, in lists, errors and counts alike.
/// - **Hidden is missing.** An entry the app may not look up, or one inside a folder it may not, answers `not_found`
///   with exactly the words of a path nothing is at.
/// - **Refusals name the action**, never another path, a folder rule or a role.
/// - **Recursive operations** (copy, move, rename, delete of a folder) are refused when anything below would be
///   refused for that action, or is hidden: with the same words as refusing the folder itself.
/// - **The lock.** While the app is locked with AI apps paused, everything is turned away.
/// - **Logs** hold the tool and the outcome's code, never a path, a name or content.
public final class ThisMacTools: Sendable {
    let grants: AIAppGrants
    let source: any AgentVaultSource
    let files: any FileToolsContract
    let isPaused: @Sendable () -> Bool
    private let trees = Mutex<[String: CachedTree]>([:])
    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "ai-tools")

    struct CachedTree {
        var generation: UInt64
        var revision: UInt64
        var tree: DesktopVaultTree
    }

    public init(grants: AIAppGrants, source: any AgentVaultSource, files: any FileToolsContract = SwiftFileTools(),
                isPaused: @escaping @Sendable () -> Bool) {
        self.grants = grants
        self.source = source
        self.files = files
        self.isPaused = isPaused
    }

    /// What the app's lock and the bridge say while AI apps are paused (the bridge's own words).
    public static let pausedText = "Vaulthalla Desktop is locked. Unlock it to let AI apps work."

    public func handle(_ request: AgentRequest) async -> AgentAnswer {
        guard let client = request.agent else {
            return AgentAnswer(refused: "This bridge didn't say which AI app it serves, so this Mac offers it nothing.",
                               reason: .unknownClient)
        }
        if isPaused() { return AgentAnswer(refused: Self.pausedText, reason: .paused) }
        switch request.method {
        case .list:
            return AgentAnswer(tools: await tools(for: client))
        case .call:
            let name = request.name ?? ""
            let result = await call(name, request.arguments ?? [:], client: client)
            return AgentAnswer(result: result)
        }
    }

    // MARK: tools/list

    /// The held vaults this app has an enabled grant on.
    func grantedVaults(_ client: AgentClient) async -> [HeldVault] {
        guard grants.state.book != nil else { return [] }
        return await source.heldVaults().filter { grants.grant(client, $0.uid)?.enabled == true }
    }

    public func tools(for client: AgentClient) async -> [JSONValue] {
        let vaults = await grantedVaults(client)
        var permissions: Set<String> = []
        for vault in vaults {
            guard let grant = grants.grant(client, vault.uid) else { continue }
            permissions.formUnion(grants.role(grant.role)?.granted ?? [])
            for o in grant.overrides where o.enabled && o.effect == .allow { permissions.insert(o.permission) }
        }
        return ThisMacCatalog.offered(permissions, anyGrant: !vaults.isEmpty, files: files)
    }

    /// Which apps have any enabled grant on a vault held here (what the bridge's hint says while the app is closed).
    public func clientsWithAccess() async -> [AgentClient] {
        var out: [AgentClient] = []
        for client in AgentClient.allCases where !(await grantedVaults(client)).isEmpty { out.append(client) }
        return out
    }

    // MARK: tools/call

    func call(_ name: String, _ arguments: JSONValue, client: AgentClient) async -> JSONValue {
        if name == ThisMacCatalog.vaultsListName {
            Self.log.info("\(name, privacy: .public): ok")
            return await vaultsList(client)
        }
        let offered = await tools(for: client).compactMap { $0["name"]?.stringValue }
        guard offered.contains(name) else {
            Self.log.info("tool not offered")
            return SwiftFileTools.error(ThisMacCatalog.requires[name] == nil && name != ThisMacCatalog.vaultsListName
                ? "This Mac has no tool \(name)."
                : "\(client.displayName) has no access on this Mac that lets it use \(name).")
        }
        let request: FileToolRequest
        switch files.prepare(name, arguments) {
        case .finished(let result):
            Self.log.info("\(name, privacy: .public): finished before running")
            return result
        case .request(let r): request = r
        }
        let outcome = await run(request, client: client)
        if case .refused(let code, _) = outcome {
            Self.log.info("\(name, privacy: .public): \(code.rawValue, privacy: .public)")
        } else {
            Self.log.info("\(name, privacy: .public): ok")
        }
        return files.finish(request, outcome)
    }

    func vaultsList(_ client: AgentClient) async -> JSONValue {
        var rows: [JSONValue] = []
        for vault in await grantedVaults(client) {
            guard let grant = grants.grant(client, vault.uid) else { continue }
            let browse = grants.decide(client, .list, in: vault.uid, path: "/", exists: true, isDirectory: true).allowed
            var row: JSONObject = [
                "name": .string(vault.name), "vault_uid": .string(vault.uid), "browse": .bool(browse), "manage": false,
                "via": ["vault_role"], "is_active": true, "in_finder": .bool(vault.inFinder),
            ]
            if let role = grants.role(grant.role) { row["role"] = .string(role.name) }
            rows.append(.object(row))
        }
        return SwiftFileTools.result(text: SwiftFileTools.pretty(["vaults": .array(rows)]), isError: false)
    }

    // MARK: running a request

    static let missing = "Nothing is at that path."
    static let noVault = "No vault by that name or id."

    func run(_ request: FileToolRequest, client: AgentClient) async -> FileToolOutcome {
        let vaults = await grantedVaults(client)
        let reference = request.vault
        var held = vaults.filter { $0.uid == reference }
        if held.isEmpty { held = vaults.filter { $0.name.compare(reference, options: .caseInsensitive) == .orderedSame } }
        guard let vault = held.first else { return .refused(.notFound, Self.noVault) }
        guard held.count == 1 else {
            return .refused(.notFound, "Several vaults have that name: use its vault_uid from vaults_accessible_list.")
        }
        let engine: any VaultEngineAccess
        switch await source.engine(for: vault.uid) {
        case .ready(let access): engine = access
        case .unavailable(let why): return .refused(.busy, why)
        }
        let tree: DesktopVaultTree
        switch await currentTree(vault.uid, engine) {
        case .success(let t): tree = t
        case .failure(let failure): return Self.outcome(failure)
        }
        let view = VaultView(client: client, vault: vault.uid, grants: grants, tree: tree)
        let app = client.displayName
        switch request {
        case let .list(_, path, limit, cursor, search):
            return list(view, path: path, limit: limit, cursor: cursor, search: search, app: app)
        case let .read(_, path, offset, length, base64):
            guard let item = view.find(path) else { return .refused(.notFound, Self.missing) }
            if item.isDirectory { return .refused(.unsupported, "That's a folder: list it with fs_list.") }
            if item.kind == .symlink { return .refused(.unsupported, "That's a link; links aren't followed.") }
            guard view.allowed(.download, view.path(item), exists: true, isDirectory: false) else {
                return .refused(.denied, "\(app) may not read this file.")
            }
            let size = item.size ?? 0
            guard offset < size else { return .bytes(view.entry(item), offset: offset, data: Data(), base64: base64) }
            return await perform(engine, .read(uid: item.uid, offset: offset, length: min(length, size - offset),
                                               expect: [place(view, item)])) { answer in
                guard case .content(let entry, let data) = answer else { return .refused(.changed, Self.changedText) }
                var shown = view.entry(item)
                shown.version = entry.generation
                shown.size = entry.size
                return .bytes(shown, offset: offset, data: data, base64: base64)
            }
        case let .write(_, path, data, replaceVersion):
            return await write(view, engine, path: path, data: data, replaceVersion: replaceVersion, app: app)
        case let .mkdir(_, path):
            guard let (folder, name) = view.slot(path) else { return .refused(.notFound, Self.missing) }
            let target = Self.join(view.path(folder), name)
            let refusal = FileToolOutcome.refused(.denied, "\(app) may not create a folder there.")
            if let existing = view.child(folder, named: name) {
                return view.sees(existing) ? .refused(.exists, "Something is already at that path.") : refusal
            }
            guard view.allowed(.touch, target, exists: false, isDirectory: true) else { return refusal }
            return await perform(engine, .mkdir(parent: folder.uid, name: name, expect: [place(view, folder)],
                                                free: [EngineName(parent: folder.uid, name: name)])) { answer in
                guard case .entry(let e, _) = answer else { return .done(nil) }
                return .done(FileEntry(name: e.name, path: target, kind: .folder, size: nil, modified: e.mtime,
                                       version: nil, target: nil))
            }
        case let .rename(_, path, to):
            return await rename(view, engine, path: path, to: to, app: app)
        case let .copy(_, path, to):
            return await copy(view, engine, path: path, to: to, app: app)
        case let .delete(_, path, recursive):
            guard let item = view.find(path) else { return .refused(.notFound, Self.missing) }
            guard item.uid != view.root.uid else { return .refused(.unsupported, "The top of a vault can't be deleted.") }
            let refusal = FileToolOutcome.refused(.denied, "\(app) may not delete this.")
            let below = view.descendants(item)
            if item.isDirectory, !below.isEmpty, !recursive {
                // A folder holding only what the app can't see is refused as any other refusal is: nothing said of it.
                return view.children(item).isEmpty ? refusal
                    : .refused(.notEmpty, "That folder isn't empty: pass recursive to delete it with everything in it.")
            }
            for x in [item] + below {
                guard view.sees(x), view.allowed(.delete, view.path(x), exists: true, isDirectory: x.isDirectory) else {
                    return refusal
                }
            }
            return await perform(engine, .trash(uid: item.uid, expect: [place(view, item)])) { _ in .done(nil) }
        }
    }

    func list(_ view: VaultView, path: String, limit: Int, cursor: Int, search: String?, app: String) -> FileToolOutcome {
        guard let item = view.find(path) else { return .refused(.notFound, Self.missing) }
        guard item.isDirectory else {
            if search != nil { return .refused(.unsupported, "Search looks below a folder: give a folder's path.") }
            return .entries(view.entry(item), [view.entry(item)], total: 1, next: nil)
        }
        let here = view.path(item)
        guard view.allowed(.list, here, exists: true, isDirectory: true) else {
            return .refused(.denied, "\(app) may not list this folder.")
        }
        var shown: [DesktopVaultTree.Item]
        if let search {
            let needle = VaultView.folded(search)
            var found: [DesktopVaultTree.Item] = []
            var queue = [item]
            var next = 0
            while next < queue.count {
                let folder = queue[next]
                next += 1
                for c in view.children(folder) {
                    if VaultView.folded(c.name).contains(needle) { found.append(c) }
                    if c.isDirectory, view.allowed(.list, view.path(c), exists: true, isDirectory: true) { queue.append(c) }
                }
            }
            shown = found.sorted {
                let byName = $0.name.localizedStandardCompare($1.name)
                return byName == .orderedSame ? view.path($0) < view.path($1) : byName == .orderedAscending
            }
        } else {
            shown = view.children(item)
        }
        let total = shown.count
        let page = Array(shown.dropFirst(cursor).prefix(limit))
        let nextCursor = cursor + page.count < total ? cursor + page.count : nil
        return .entries(view.entry(item), page.map(view.entry), total: total, next: nextCursor)
    }

    func write(_ view: VaultView, _ engine: any VaultEngineAccess, path: String, data: Data, replaceVersion: String?,
               app: String) async -> FileToolOutcome {
        guard data.count <= SwiftFileTools.writeCap else {
            return .refused(.tooLarge, "At most 4 MiB can be written in one call.")
        }
        if let replaceVersion {
            guard let item = view.find(path) else { return .refused(.notFound, Self.missing) }
            guard item.kind == .file else { return .refused(.exists, "Something that isn't a file is at that path.") }
            guard view.allowed(.overwrite, view.path(item), exists: true, isDirectory: false) else {
                return .refused(.denied, "\(app) may not change this file.")
            }
            guard item.generation == replaceVersion else {
                return .refused(.changed, "The file changed since that version was read: read it again first.")
            }
            return await perform(engine, .write(parent: nil, name: nil, replacing: item.uid, expectedGeneration: replaceVersion,
                                                data: data, expect: [place(view, item)], free: [])) { answer in
                guard case .entry(let e, _) = answer else { return .done(nil) }
                return .done(Self.entry(e, path: view.path(item)))
            }
        }
        guard let (folder, name) = view.slot(path) else { return .refused(.notFound, Self.missing) }
        let target = Self.join(view.path(folder), name)
        let refusal = FileToolOutcome.refused(.denied, "\(app) may not add a file there.")
        if let existing = view.child(folder, named: name) {
            guard view.sees(existing) else { return refusal }
            return .refused(.exists, existing.kind == .file
                ? "A file is already at that path: pass its version as replace_version to replace it."
                : "Something that isn't a file is at that path.")
        }
        guard view.allowed(.upload, target, exists: false, isDirectory: false) else { return refusal }
        return await perform(engine, .write(parent: folder.uid, name: name, replacing: nil, expectedGeneration: nil, data: data,
                                            expect: [place(view, folder)], free: [EngineName(parent: folder.uid, name: name)])) { answer in
            guard case .entry(let e, _) = answer else { return .done(nil) }
            return .done(Self.entry(e, path: target))
        }
    }

    /// A move or rename (`vh fs mv`): within one folder Rename, into another Move plus what creating each carried entry
    /// at its new path needs; both ends decided for the entry and everything below it.
    func rename(_ view: VaultView, _ engine: any VaultEngineAccess, path: String, to: String, app: String) async -> FileToolOutcome {
        guard let item = view.find(path) else { return .refused(.notFound, Self.missing) }
        guard item.uid != view.root.uid else { return .refused(.unsupported, "The top of a vault can't be renamed or moved.") }
        guard let (folder, name) = view.slot(to) else { return .refused(.notFound, Self.missing) }
        let sameFolder = folder.uid == item.parent
        let refusal = FileToolOutcome.refused(.denied, sameFolder ? "\(app) may not rename this." : "\(app) may not move this there.")
        if let existing = view.child(folder, named: name) {
            if existing.uid == item.uid { return .done(view.entry(item)) }
            return view.sees(existing) ? .refused(.exists, "Something is already at that path; it is never replaced.") : refusal
        }
        if item.isDirectory, view.isWithin(folder, item) {
            return .refused(.unsupported, "A folder can't be moved into itself.")
        }
        let from = view.path(item), dest = Self.join(view.path(folder), name)
        for x in [item] + view.descendants(item) {
            let old = view.path(x), new = dest + old.dropFirst(from.count)
            guard view.sees(x) else { return refusal }
            if sameFolder {
                guard view.allowed(.rename, old, exists: true, isDirectory: x.isDirectory),
                      view.allowed(.rename, new, exists: true, isDirectory: x.isDirectory)
                else { return refusal }
            } else {
                guard view.allowed(.move, old, exists: true, isDirectory: x.isDirectory),
                      view.allowed(x.isDirectory ? .touch : .upload, new, exists: false, isDirectory: x.isDirectory)
                else { return refusal }
            }
        }
        let free = [EngineName(parent: folder.uid, name: name)]
        let request: EngineRequest = sameFolder
            ? .rename(uid: item.uid, name: name, expect: [place(view, item)], free: free)
            : .move(uid: item.uid, parent: folder.uid, name: VaultView.same(name, item.name) ? nil : name,
                    expect: [place(view, item), place(view, folder)], free: free)
        return await perform(engine, request) { _ in
            var moved = view.entry(item)
            moved.name = name
            moved.path = dest
            return .done(moved)
        }
    }

    /// Copy on every source, Read on source files, creating at each destination: all decided before anything is written.
    func copy(_ view: VaultView, _ engine: any VaultEngineAccess, path: String, to: String, app: String) async -> FileToolOutcome {
        guard let item = view.find(path) else { return .refused(.notFound, Self.missing) }
        guard item.uid != view.root.uid else { return .refused(.unsupported, "The top of a vault can't be copied.") }
        guard let (folder, name) = view.slot(to) else { return .refused(.notFound, Self.missing) }
        let refusal = FileToolOutcome.refused(.denied, "\(app) may not copy this there.")
        if let existing = view.child(folder, named: name) {
            return view.sees(existing) ? .refused(.exists, "Something is already at that path; it is never replaced.") : refusal
        }
        if item.isDirectory, view.isWithin(folder, item) {
            return .refused(.unsupported, "A folder can't be copied into itself.")
        }
        let from = view.path(item), dest = Self.join(view.path(folder), name)
        let all = [item] + view.descendants(item)
        for x in all {
            let old = view.path(x), new = dest + old.dropFirst(from.count)
            guard view.sees(x), view.allowed(.copy, old, exists: true, isDirectory: x.isDirectory),
                  x.isDirectory || view.allowed(.download, old, exists: true, isDirectory: false),
                  view.allowed(x.isDirectory ? .touch : .upload, new, exists: false, isDirectory: x.isDirectory)
            else { return refusal }
        }
        if all.contains(where: { $0.kind == .symlink }) {
            return .refused(.unsupported, "Links can't be copied on this Mac.")
        }
        // Parents before children: each copy goes into its parent's copy.
        var made: [String: String] = [item.parent ?? "": folder.uid]
        var done = 0
        for x in all {
            guard let parentCopy = made[x.parent ?? ""] else { break }
            let copyName = x.uid == item.uid ? name : x.name
            let request: EngineRequest = x.isDirectory
                ? .mkdir(parent: parentCopy, name: copyName, expect: [], free: [EngineName(parent: parentCopy, name: copyName)])
                : .copyFile(uid: x.uid, parent: parentCopy, name: copyName, expect: [place(view, x)],
                            free: [EngineName(parent: parentCopy, name: copyName)])
            do throws(EngineOpFailure) {
                if case .entry(let e, _) = try await engine.perform(request) { made[x.uid] = e.uid }
                done += 1
            } catch {
                if done == 0 { return Self.outcome(error) }
                return .refused(.changed, "Copied \(done) of \(all.count) entries; the rest wasn't copied (\(Self.words(error))).")
            }
            if x.uid == item.uid, x.isDirectory == false { break }
        }
        var copied = view.entry(item)
        copied.name = name
        copied.path = dest
        return .done(copied)
    }

    // MARK: plumbing

    static let changedText = "The vault changed while this ran, so nothing was done. Look again and retry."

    func place(_ view: VaultView, _ item: DesktopVaultTree.Item) -> EnginePlace { EnginePlace(uid: item.uid, path: view.path(item)) }

    func perform(_ engine: any VaultEngineAccess, _ request: EngineRequest,
                 _ then: (EngineAnswer) -> FileToolOutcome) async -> FileToolOutcome {
        do throws(EngineOpFailure) {
            return then(try await engine.perform(request))
        } catch {
            return Self.outcome(error)
        }
    }

    /// The tree as the engine holds it now: read again only when the change log moved.
    func currentTree(_ uid: String, _ engine: any VaultEngineAccess) async -> Result<DesktopVaultTree, EngineOpFailure> {
        do throws(EngineOpFailure) {
            guard case .position(let generation, let revision) = try await engine.perform(.position) else {
                return .failure(.unavailable("This vault can't be read now."))
            }
            if let cached = trees.withLock({ $0[uid] }), cached.generation == generation, cached.revision == revision {
                return .success(cached.tree)
            }
            guard case .entries(let root, let entries, let g, let r) = try await engine.perform(.snapshot) else {
                return .failure(.unavailable("This vault can't be read now."))
            }
            let tree = DesktopVaultTree(rootUID: root, entries: entries)
            trees.withLock { $0[uid] = CachedTree(generation: g, revision: r, tree: tree) }
            return .success(tree)
        } catch {
            return .failure(error)
        }
    }

    static func outcome(_ failure: EngineOpFailure) -> FileToolOutcome {
        switch failure {
        case .changed: return .refused(.changed, changedText)
        case .unavailable(let why): return .refused(.busy, why)
        case .engine(let status, _):
            switch status {
            case VaultStatus.nameExists: return .refused(.exists, "Something is already at that path.")
            case VaultStatus.notFound, VaultStatus.notADirectory: return .refused(.notFound, missing)
            case VaultStatus.invalidName: return .refused(.unsupported, "That name can't be used in a vault.")
            case VaultStatus.invalidMove: return .refused(.unsupported, "That can't be moved there.")
            case VaultStatus.writerFloor, VaultStatus.applyStopped, VaultStatus.keyNotAdded:
                return .refused(.readOnly, "This vault can't be changed on this Mac now; Vaulthalla says why on its This Mac page.")
            case VaultStatus.busy: return .refused(.busy, "The vault is busy. Try again in a moment.")
            default: return .refused(.busy, "The vault couldn't do this (\(words(failure))).")
            }
        }
    }

    static func words(_ failure: EngineOpFailure) -> String {
        switch failure {
        case .changed: "the vault changed meanwhile"
        case .unavailable(let why): why
        case .engine(_, let name): name
        }
    }

    static func join(_ folder: String, _ name: String) -> String { folder == "/" ? "/" + name : folder + "/" + name }

    static func entry(_ e: VaultEntry, path: String) -> FileEntry {
        FileEntry(name: e.name, path: path, kind: e.kind == .directory ? .folder : e.kind == .symlink ? .link : .file,
                  size: e.size, modified: e.mtime, version: e.kind == .file ? e.generation : nil, target: e.target)
    }
}
