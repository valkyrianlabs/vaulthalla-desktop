public import Foundation

/// The engine operations AI apps' tools need (design/lite-node.md, "Access: one owner", part B), as values: run on a
/// vault's engine by whichever process holds it, the app (``DesktopVaultSession``'s) or the File Provider extension
/// while Finder shows the vault (``ExtensionEngineHost``'s, reached through its File Provider service). One
/// implementation for both, ``EngineOps/run(_:on:)``.
///
/// The app decides every request on the vault's tree before asking; each operation then carries what that decision
/// assumed (``EnginePlace``: an entry still at its path, a name still free in a folder), checked on the engine right
/// before acting. If anything moved meanwhile nothing is done and the answer is ``EngineOpFailure/changed``.
public enum EngineRequest: Sendable, Hashable, Codable {
    /// The change log's position: when it moved, a tree read before is stale.
    case position
    /// Every live entry (the working content), root first.
    case snapshot
    /// Plaintext bytes `[offset, offset + length)` of a file.
    case read(uid: String, offset: UInt64, length: UInt64, expect: [EnginePlace])
    /// A new file `name` in `parent`, or new content for `replacing` from `expectedGeneration`.
    case write(parent: String?, name: String?, replacing: String?, expectedGeneration: String?, data: Data,
               expect: [EnginePlace], free: [EngineName])
    case mkdir(parent: String, name: String, expect: [EnginePlace], free: [EngineName])
    /// `since` (here, in ``move`` and in ``trash``): for a folder, the change log's position the decision was made at.
    /// The decision covered everything below the folder, so any change since refuses it.
    case rename(uid: String, name: String, expect: [EnginePlace], free: [EngineName], since: EnginePosition?)
    case move(uid: String, parent: String, name: String?, expect: [EnginePlace], free: [EngineName], since: EnginePosition?)
    /// A file's current content into a new file `name` in `parent`, streamed through the sealer.
    case copyFile(uid: String, parent: String, name: String, expect: [EnginePlace], free: [EngineName])
    /// Into the vault's trash (never further).
    case trash(uid: String, expect: [EnginePlace], since: EnginePosition?)
}

/// Where a vault's change log stands.
public struct EnginePosition: Sendable, Hashable, Codable {
    public var generation: UInt64
    public var revision: UInt64

    public init(generation: UInt64, revision: UInt64) {
        self.generation = generation
        self.revision = revision
    }
}

/// An entry the request assumes is still where the app decided on it.
public struct EnginePlace: Sendable, Hashable, Codable {
    public var uid: String
    /// Vault-absolute ("/docs/a.txt"; "/" for the root).
    public var path: String

    public init(uid: String, path: String) {
        self.uid = uid
        self.path = path
    }
}

/// A name the request assumes is still free in a folder.
public struct EngineName: Sendable, Hashable, Codable {
    public var parent: String
    public var name: String

    public init(parent: String, name: String) {
        self.parent = parent
        self.name = name
    }
}

public enum EngineAnswer: Sendable, Hashable, Codable {
    case position(generation: UInt64, revision: UInt64)
    case entries(root: String, entries: [VaultEntry], generation: UInt64, revision: UInt64)
    case content(entry: VaultEntry, data: Data)
    /// `conflict`: a write met another edit (both kept).
    case entry(VaultEntry, conflict: Bool)
    case done
}

/// Why an operation wasn't done.
public enum EngineOpFailure: Error, Sendable, Hashable, Codable {
    /// Something the request assumed no longer holds: nothing was done.
    case changed
    /// The engine refused: its status and stable name (no paths, names or content).
    case engine(status: Int32, name: String)
    /// No engine to run it on now, with why in words.
    case unavailable(String)

    public init(_ error: VaultError) {
        self = .engine(status: error.status, name: error.name)
    }
}

public enum EngineOps {
    /// Runs `request` on `vault`, synchronously (call it on the engine's queue: ``Vault/perform(_:)``).
    public static func run(_ request: EngineRequest, on vault: Vault) throws(EngineOpFailure) -> EngineAnswer {
        do {
            switch request {
            case .position:
                let s = try vault.status()
                return .position(generation: s.generation, revision: s.revision)
            case .snapshot:
                let s = try vault.status()
                let root = try vault.rootUID()
                var entries: [VaultEntry] = []
                if let e = try vault.stat(root) { entries.append(e) }
                var queue = [root]
                while let folder = queue.popLast() {
                    for e in try vault.list(folder) where !e.trashed && e.kind != .tombstone {
                        entries.append(e)
                        if e.kind == .directory { queue.append(e.uid) }
                    }
                }
                return .entries(root: root, entries: entries, generation: s.generation, revision: s.revision)
            case let .read(uid, offset, length, expect):
                try check(expect, [], on: vault)
                guard let entry = try vault.stat(uid), entry.kind == .file, !entry.trashed else { throw EngineOpFailure.changed }
                let data = try vault.readData(uid, offset: offset, length: length)
                return .content(entry: entry, data: data)
            case let .write(parent, name, replacing, expectedGeneration, data, expect, free):
                try check(expect, free, on: vault)
                if let replacing {
                    guard let current = try vault.stat(replacing), current.kind == .file, !current.trashed,
                          current.generation == expectedGeneration
                    else { throw EngineOpFailure.changed }
                }
                let (entry, conflict) = try vault.write(data, parent: replacing == nil ? parent : nil,
                                                        name: replacing == nil ? name : nil, uid: replacing,
                                                        expectedGeneration: expectedGeneration)
                return .entry(entry, conflict: conflict)
            case let .mkdir(parent, name, expect, free):
                try check(expect, free, on: vault)
                return .entry(try vault.mkdir(parent: parent, name: name), conflict: false)
            case let .rename(uid, name, expect, free, since):
                try check(expect, free, since, on: vault)
                try vault.rename(uid, to: name)
                return .done
            case let .move(uid, parent, name, expect, free, since):
                try check(expect, free, since, on: vault)
                try vault.move(uid, into: parent, name: name)
                return .done
            case let .copyFile(uid, parent, name, expect, free):
                try check(expect, free, on: vault)
                guard let source = try vault.stat(uid), source.kind == .file else { throw EngineOpFailure.changed }
                let w = try vault.beginWrite(parent: parent, name: name, size: source.size)
                var failure: VaultError?
                try vault.read(uid) { chunk in
                    do throws(VaultError) { try w.write(chunk) } catch {
                        failure = error
                        return false
                    }
                    return true
                }
                if let failure { throw failure }
                let (entry, _) = try w.finish()
                return .entry(entry, conflict: false)
            case let .trash(uid, expect, since):
                try check(expect, [], since, on: vault)
                try vault.trashEntry(uid)
                return .done
            }
        } catch let error as EngineOpFailure {
            throw error
        } catch let error as VaultError {
            throw EngineOpFailure(error)
        } catch {
            throw .unavailable("The vault's engine failed.")
        }
    }

    /// Every place still holds, every name is still free and, with `since`, nothing in the vault changed since then;
    /// otherwise ``EngineOpFailure/changed``.
    static func check(_ places: [EnginePlace], _ free: [EngineName], _ since: EnginePosition? = nil, on vault: Vault) throws {
        if let since {
            let now = try vault.status()
            guard now.generation == since.generation, now.revision == since.revision else { throw EngineOpFailure.changed }
        }
        for place in places {
            guard try path(of: place.uid, in: vault) == place.path else { throw EngineOpFailure.changed }
        }
        for slot in free {
            guard let folder = try vault.stat(slot.parent), folder.kind == .directory, !folder.trashed else {
                throw EngineOpFailure.changed
            }
            let taken = try vault.list(slot.parent).contains {
                !$0.trashed && $0.kind != .tombstone && $0.name.precomposedStringWithCanonicalMapping
                    == slot.name.precomposedStringWithCanonicalMapping
            }
            if taken { throw EngineOpFailure.changed }
        }
    }

    /// Where a live entry is now ("/" for the root); nil when it is gone, trashed or not under the root.
    static func path(of uid: String, in vault: Vault) throws(VaultError) -> String? {
        let root = try vault.rootUID()
        var names: [String] = []
        var current = uid
        var steps = 0
        while current != root {
            guard let e = try vault.stat(current), !e.trashed, e.kind != .tombstone, let parent = e.parent,
                  steps < 4096
            else { return nil }
            names.append(e.name)
            current = parent
            steps += 1
        }
        return "/" + names.reversed().joined(separator: "/")
    }
}
