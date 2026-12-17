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
        var position: EnginePosition
        var tree: DesktopVaultTree
    }

    public init(grants: AIAppGrants, source: any AgentVaultSource, files: any FileToolsContract = VLMcpFileTools(),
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

    /// The tools this app is offered now, by name.
    func offered(_ client: AgentClient) async -> Set<String> {
        let vaults = await grantedVaults(client)
        var permissions: Set<String> = []
        for vault in vaults {
            guard let grant = grants.grant(client, vault.uid) else { continue }
            permissions.formUnion(grants.role(grant.role)?.granted ?? [])
            for o in grant.overrides where o.enabled && o.effect == .allow { permissions.insert(o.permission) }
        }
        return ThisMacCatalog.offeredNames(permissions, anyGrant: !vaults.isEmpty)
    }

    public func tools(for client: AgentClient) async -> [JSONValue] {
        ThisMacCatalog.definitions(await offered(client), files: files)
    }

    /// Which apps have any enabled grant on a vault held here (what the bridge's hint says while the app is closed).
    public func clientsWithAccess() async -> [AgentClient] {
        var out: [AgentClient] = []
        for client in AgentClient.allCases where !(await grantedVaults(client)).isEmpty { out.append(client) }
        return out
    }

    // MARK: tools/call

    func call(_ name: String, _ arguments: JSONValue, client: AgentClient) async -> JSONValue {
        let offered = await offered(client)
        if name == ThisMacCatalog.vaultsListName, offered.contains(name) {
            Self.log.info("\(name, privacy: .public): ok")
            return await vaultsList(client)
        }
        // Every call is checked here, whatever the bridge did: an unknown or unoffered tool, bad arguments, a path the
        // library refuses, too much data, a delete without the human's confirmation.
        let prepared: PreparedFileCall
        switch files.prepare(name, arguments, offered: offered) {
        case .finished(let result):
            Self.log.info("tools/call finished before running")
            return result
        case .request(let p): prepared = p
        }
        let outcome = await run(prepared.request, client: client)
        if case .refused(let code, _) = outcome {
            Self.log.info("\(name, privacy: .public): \(code.rawValue, privacy: .public)")
        } else {
            Self.log.info("\(name, privacy: .public): ok")
        }
        return files.finish(prepared, outcome)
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
        // As `vh vault list --accessible --json` answers a node's: the JSON as text.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = (try? encoder.encode(JSONValue.object(["vaults": .array(rows)]))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return ["content": [["type": "text", "text": .string(text)]], "isError": false]
    }

    // MARK: running a request

    func run(_ request: FileToolRequest, client: AgentClient) async -> FileToolOutcome {
        let vaults = await grantedVaults(client)
        let reference = request.vault
        var held = vaults.filter { $0.uid == reference }
        if held.isEmpty { held = vaults.filter { $0.name.compare(reference, options: .caseInsensitive) == .orderedSame } }
        // No such vault, or none the app has: the same answer.
        guard let vault = held.first else { return .refused(.vaultNotFound, .path) }
        guard held.count == 1 else { return .refused(.vaultAmbiguous, .path) }
        let engine: any VaultEngineAccess
        switch await source.engine(for: vault.uid) {
        case .ready(let access): engine = access
        case .unavailable: return .refused(.busy, .path)
        }
        let read: CachedTree
        switch await currentTree(vault.uid, engine) {
        case .success(let t): read = t
        case .failure(let failure): return Self.outcome(failure, at: .path)
        }
        let view = VaultView(client: client, vault: vault.uid, grants: grants, tree: read.tree, position: read.position)
        switch request {
        case let .list(_, path, limit, cursor, search):
            return list(view, path: path, limit: limit, cursor: cursor, search: search)
        case let .read(_, path, offset, length):
            let item: DesktopVaultTree.Item
            switch view.locate(path) {
            case .entry(let found): item = found
            case .none: return .refused(.notFound, .path)
            case .throughFile: return .refused(.notFolder, .pathFolder)
            }
            if item.isDirectory { return .refused(.isFolder, .path) }
            if item.kind == .symlink { return .refused(.isLink, .path) }
            guard view.allowed(.download, view.path(item), exists: true, isDirectory: false) else { return .refused(.denied, .path) }
            let size = item.size ?? 0
            guard offset < size else { return .bytes(Data(), size: size, version: item.generation ?? "") }
            return await perform(engine, .read(uid: item.uid, offset: offset, length: min(length, size - offset),
                                               expect: [place(view, item)]), at: .path) { answer in
                guard case .content(let entry, let data) = answer else { return .refused(.changed, .path) }
                return .bytes(data, size: entry.size ?? size, version: entry.generation ?? "")
            }
        case let .write(_, path, data, replaceVersion):
            return await write(view, engine, path: path, data: data, replaceVersion: replaceVersion)
        case let .mkdir(_, path):
            let folder: DesktopVaultTree.Item, name: String
            switch view.slot(path) {
            case .success(let s): (folder, name) = s
            case .failure(.noFolder): return .refused(.notFound, .pathFolder)
            case .failure(.notFolder): return .refused(.notFolder, .pathFolder)
            }
            let target = Self.join(view.path(folder), name)
            if let existing = view.child(folder, named: name) {
                return view.sees(existing) ? .refused(.exists, .path) : .refused(.denied, .path)
            }
            guard view.allowed(.touch, target, exists: false, isDirectory: true) else { return .refused(.denied, .path) }
            return await perform(engine, .mkdir(parent: folder.uid, name: name, expect: [place(view, folder)],
                                                free: [EngineName(parent: folder.uid, name: name)]), at: .path) { answer in
                guard case .entry(let e, _) = answer else { return .done(nil, trashed: false) }
                return .done(Self.entry(e, path: target), trashed: false)
            }
        case let .rename(_, path, to):
            return await rename(view, engine, path: path, to: to)
        case let .copy(_, path, to):
            return await copy(view, engine, path: path, to: to)
        case let .delete(_, path, recursive):
            guard let item = view.find(path) else {
                if case .throughFile = view.locate(path) { return .refused(.notFolder, .pathFolder) }
                return .refused(.notFound, .path)
            }
            guard item.uid != view.root.uid else { return .refused(.denied, .path) }
            let below = view.descendants(item)
            if item.isDirectory, !below.isEmpty, !recursive {
                // A folder holding only what the app can't see is refused as any refusal is: nothing said of it.
                return view.children(item).isEmpty ? .refused(.denied, .path) : .refused(.notEmpty, .path)
            }
            for x in [item] + below {
                guard view.sees(x), view.allowed(.delete, view.path(x), exists: true, isDirectory: x.isDirectory) else {
                    return .refused(.denied, .path)
                }
            }
            return await perform(engine, .trash(uid: item.uid, expect: [place(view, item)], since: view.since(item)), at: .path) { _ in
                .done(nil, trashed: true)
            }
        }
    }

    func list(_ view: VaultView, path: String, limit: Int, cursor: String, search: String) -> FileToolOutcome {
        let item: DesktopVaultTree.Item
        switch view.locate(path) {
        case .entry(let found): item = found
        case .none: return .refused(.notFound, .path)
        case .throughFile: return .refused(.notFolder, .pathFolder)
        }
        guard item.isDirectory else {
            return .listing(item.kind == .symlink ? .link : .file, [view.entry(item)], next: nil)
        }
        guard view.allowed(.list, view.path(item), exists: true, isDirectory: true) else { return .refused(.denied, .path) }
        // The cursor is this host's own: the offset of the next page, in decimal.
        guard let start = cursor.isEmpty ? 0 : Int(cursor), start >= 0 else { return .refused(.badCursor, .path) }
        var shown: [DesktopVaultTree.Item]
        if !search.isEmpty {
            var found: [DesktopVaultTree.Item] = []
            var queue = [item]
            var next = 0
            while next < queue.count {
                let folder = queue[next]
                next += 1
                for c in view.children(folder) {
                    if VLMcpFileTools.matches(search, c.name) { found.append(c) }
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
        let page = Array(shown.dropFirst(start).prefix(limit))
        let end = start + page.count
        return .listing(.folder, page.map(view.entry), next: end < shown.count ? String(end) : nil)
    }

    func write(_ view: VaultView, _ engine: any VaultEngineAccess, path: String, data: Data,
               replaceVersion: String?) async -> FileToolOutcome {
        let located = view.locate(path)
        if case .throughFile = located { return .refused(.notFolder, .pathFolder) }
        if let replaceVersion {
            guard case .entry(let item) = located else { return .refused(.notFound, .path) }
            if item.isDirectory { return .refused(.isFolder, .path) }
            guard item.kind == .file else { return .refused(.isLink, .path) }
            guard view.allowed(.overwrite, view.path(item), exists: true, isDirectory: false) else { return .refused(.denied, .path) }
            // The engine keeps both sides of a write that meets another edit: compare first, so a stale version is
            // refused here and only a race in the last moment leaves a conflict copy, never a lost file.
            guard item.generation == replaceVersion else { return .refused(.changed, .path) }
            return await perform(engine, .write(parent: nil, name: nil, replacing: item.uid, expectedGeneration: replaceVersion,
                                                data: data, expect: [place(view, item)], free: []), at: .path) { answer in
                guard case .entry(let e, _) = answer else { return .done(nil, trashed: false) }
                return .done(Self.entry(e, path: view.path(item)), trashed: false)
            }
        }
        let folder: DesktopVaultTree.Item, name: String
        switch view.slot(path) {
        case .success(let s): (folder, name) = s
        case .failure(.noFolder): return .refused(.notFound, .pathFolder)
        case .failure(.notFolder): return .refused(.notFolder, .pathFolder)
        }
        let target = Self.join(view.path(folder), name)
        if let existing = view.child(folder, named: name) {
            guard view.sees(existing) else { return .refused(.denied, .path) }
            return .refused(existing.isDirectory ? .isFolder : .exists, .path)
        }
        guard view.allowed(.upload, target, exists: false, isDirectory: false) else { return .refused(.denied, .path) }
        return await perform(engine, .write(parent: folder.uid, name: name, replacing: nil, expectedGeneration: nil, data: data,
                                            expect: [place(view, folder)], free: [EngineName(parent: folder.uid, name: name)]),
                             at: .path) { answer in
            guard case .entry(let e, _) = answer else { return .done(nil, trashed: false) }
            return .done(Self.entry(e, path: target), trashed: false)
        }
    }

    struct Refused: Error {
        var code: FileRefusal
        var at: FileAt
        init(_ code: FileRefusal, _ at: FileAt) {
            self.code = code
            self.at = at
        }
    }

    /// The source and destination of a copy or rename, resolved and checked the same way for both.
    func ends(_ view: VaultView, path: String, to: String)
        -> Result<(item: DesktopVaultTree.Item, folder: DesktopVaultTree.Item, name: String), Refused>
    {
        let item: DesktopVaultTree.Item
        switch view.locate(path) {
        case .entry(let found): item = found
        case .none: return .failure(Refused(.notFound, .path))
        case .throughFile: return .failure(Refused(.notFolder, .pathFolder))
        }
        guard item.uid != view.root.uid else { return .failure(Refused(.denied, .path)) }
        switch view.slot(to) {
        case .success(let s):
            if let existing = view.child(s.folder, named: s.name), existing.uid != item.uid {
                return .failure(view.sees(existing) ? Refused(.exists, .to) : Refused(.denied, .to))
            }
            if item.isDirectory, view.isWithin(s.folder, item) { return .failure(Refused(.intoItself, .to)) }
            return .success((item, s.folder, s.name))
        case .failure(.noFolder): return .failure(Refused(.notFound, .toFolder))
        case .failure(.notFolder): return .failure(Refused(.notFolder, .toFolder))
        }
    }

    /// A move or rename (`vh fs mv`): within one folder Rename, into another Move plus what creating each carried entry
    /// at its new path needs; both ends decided for the entry and everything below it. Nothing may become readable by it
    /// (``VaultView/opensReading(_:from:to:)``).
    func rename(_ view: VaultView, _ engine: any VaultEngineAccess, path: String, to: String) async -> FileToolOutcome {
        let item: DesktopVaultTree.Item, folder: DesktopVaultTree.Item, name: String
        switch ends(view, path: path, to: to) {
        case .success(let e): (item, folder, name) = e
        case .failure(let r): return .refused(r.code, r.at)
        }
        let from = view.path(item), dest = Self.join(view.path(folder), name)
        if dest == from { return .done(view.entry(item), trashed: false) }
        let sameFolder = folder.uid == item.parent
        for x in [item] + view.descendants(item) {
            let old = view.path(x), new = dest + old.dropFirst(from.count)
            guard view.sees(x), !view.opensReading(x, from: old, to: new) else { return .refused(.denied, .path) }
            if sameFolder {
                guard view.allowed(.rename, old, exists: true, isDirectory: x.isDirectory) else { return .refused(.denied, .path) }
                guard view.allowed(.rename, new, exists: true, isDirectory: x.isDirectory) else { return .refused(.denied, .to) }
            } else {
                guard view.allowed(.move, old, exists: true, isDirectory: x.isDirectory) else { return .refused(.denied, .path) }
                guard view.allowed(x.isDirectory ? .touch : .upload, new, exists: false, isDirectory: x.isDirectory) else {
                    return .refused(.denied, .to)
                }
            }
        }
        let free = [EngineName(parent: folder.uid, name: name)]
        let request: EngineRequest = sameFolder
            ? .rename(uid: item.uid, name: name, expect: [place(view, item)], free: free, since: view.since(item))
            : .move(uid: item.uid, parent: folder.uid, name: VaultView.same(name, item.name) ? nil : name,
                    expect: [place(view, item), place(view, folder)], free: free, since: view.since(item))
        return await perform(engine, request, at: .path) { _ in
            var moved = view.entry(item)
            moved.name = name
            moved.path = dest
            return .done(moved, trashed: false)
        }
    }

    /// Copy on every source, Read on source files, creating at each destination: all decided before anything is
    /// written. The engine has no copy of its own, so each file is read and written again, folder by folder; if one
    /// step fails, the unfinished copy is deleted as any folder is, its files to the vault's trash (someone may have put one there).
    func copy(_ view: VaultView, _ engine: any VaultEngineAccess, path: String, to: String) async -> FileToolOutcome {
        let item: DesktopVaultTree.Item, folder: DesktopVaultTree.Item, name: String
        switch ends(view, path: path, to: to) {
        case .success(let e): (item, folder, name) = e
        case .failure(let r): return .refused(r.code, r.at)
        }
        let from = view.path(item), dest = Self.join(view.path(folder), name)
        if dest == from { return .refused(.exists, .to) }
        let all = [item] + view.descendants(item)
        for x in all {
            let old = view.path(x), new = dest + old.dropFirst(from.count)
            guard view.sees(x), view.allowed(.copy, old, exists: true, isDirectory: x.isDirectory),
                  x.isDirectory || view.allowed(.download, old, exists: true, isDirectory: false),
                  !view.opensReading(x, from: old, to: new)
            else { return .refused(.denied, .path) }
            guard view.allowed(x.isDirectory ? .touch : .upload, new, exists: false, isDirectory: x.isDirectory) else {
                return .refused(.denied, .to)
            }
        }
        if all.contains(where: { $0.kind == .symlink }) { return .refused(.isLink, .path) }
        var made: [String: String] = [item.parent ?? "": folder.uid]
        var top: EnginePlace?
        for x in all {
            guard let parentCopy = made[x.parent ?? ""] else { break }
            let copyName = x.uid == item.uid ? name : x.name
            let request: EngineRequest = x.isDirectory
                ? .mkdir(parent: parentCopy, name: copyName, expect: x.uid == item.uid ? [place(view, folder)] : [],
                         free: [EngineName(parent: parentCopy, name: copyName)])
                : .copyFile(uid: x.uid, parent: parentCopy, name: copyName,
                            expect: [place(view, x)] + (x.uid == item.uid ? [place(view, folder)] : []),
                            free: [EngineName(parent: parentCopy, name: copyName)])
            do throws(EngineOpFailure) {
                if case .entry(let e, _) = try await engine.perform(request) {
                    made[x.uid] = e.uid
                    if x.uid == item.uid { top = EnginePlace(uid: e.uid, path: dest) }
                }
            } catch {
                guard let top else { return Self.outcome(error, at: .path) }
                // Take the unfinished copy away; if even that fails, say only that it failed (the host logs why).
                do throws(EngineOpFailure) {
                    _ = try await engine.perform(.trash(uid: top.uid, expect: [top], since: nil))
                    return Self.outcome(error, at: .path)
                } catch {
                    Self.log.error("fs_copy: a partial copy couldn't be removed")
                    return .refused(.failed, .to)
                }
            }
        }
        var copied = view.entry(item)
        copied.name = name
        copied.path = dest
        return .done(copied, trashed: false)
    }

    // MARK: plumbing

    func place(_ view: VaultView, _ item: DesktopVaultTree.Item) -> EnginePlace { EnginePlace(uid: item.uid, path: view.path(item)) }

    func perform(_ engine: any VaultEngineAccess, _ request: EngineRequest, at: FileAt,
                 _ then: (EngineAnswer) -> FileToolOutcome) async -> FileToolOutcome {
        do throws(EngineOpFailure) {
            return then(try await engine.perform(request))
        } catch {
            return Self.outcome(error, at: at)
        }
    }

    /// The tree as the engine holds it now: read again only when the change log moved.
    func currentTree(_ uid: String, _ engine: any VaultEngineAccess) async -> Result<CachedTree, EngineOpFailure> {
        do throws(EngineOpFailure) {
            guard case .position(let generation, let revision) = try await engine.perform(.position) else {
                return .failure(.unavailable("This vault can't be read now."))
            }
            let position = EnginePosition(generation: generation, revision: revision)
            if let cached = trees.withLock({ $0[uid] }), cached.position == position { return .success(cached) }
            guard case .entries(let root, let entries, let g, let r) = try await engine.perform(.snapshot) else {
                return .failure(.unavailable("This vault can't be read now."))
            }
            let read = CachedTree(position: EnginePosition(generation: g, revision: r),
                                  tree: DesktopVaultTree(rootUID: root, entries: entries))
            trees.withLock { $0[uid] = read }
            return .success(read)
        } catch {
            return .failure(error)
        }
    }

    /// An engine failure as the app is told it: its kind, never the engine's words.
    static func outcome(_ failure: EngineOpFailure, at: FileAt) -> FileToolOutcome {
        switch failure {
        case .changed: return .refused(.changed, at)
        case .unavailable: return .refused(.busy, at)
        case .engine(let status, let name):
            switch status {
            case VaultStatus.nameExists: return .refused(.exists, at)
            case VaultStatus.notFound: return .refused(.notFound, at)
            case VaultStatus.notADirectory: return .refused(.notFolder, at)
            case VaultStatus.invalidMove: return .refused(.intoItself, at)
            case VaultStatus.writerFloor, VaultStatus.applyStopped, VaultStatus.keyNotAdded: return .refused(.readOnly, at)
            case VaultStatus.busy: return .refused(.busy, at)
            default:
                log.error("engine refused: \(name, privacy: .public)")
                return .refused(.failed, at)
            }
        }
    }

    static func join(_ folder: String, _ name: String) -> String { folder == "/" ? "/" + name : folder + "/" + name }

    static func entry(_ e: VaultEntry, path: String) -> FileEntry {
        let modified = e.mtime.flatMap { try? Date($0, strategy: .iso8601) }.map { Int64($0.timeIntervalSince1970) }
        return FileEntry(name: e.name, path: path, kind: e.kind == .directory ? .folder : e.kind == .symlink ? .link : .file,
                         size: e.size, modified: modified, version: e.kind == .file ? e.generation ?? "" : "")
    }
}
