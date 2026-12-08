public import Foundation
import Darwin

/// A Desktop-held vault's folders and files as this Mac's engine holds them (its working content: the last publish plus
/// every local change), read into memory for the app's browser, its info sidebar and search by name. Built from the
/// decrypted manifest and held only in this process: no index or name is written to disk, logged or sent anywhere.
/// Trashed entries are left out, as Finder leaves them out.
public struct DesktopVaultTree: Sendable {
    /// One folder, file or symbolic link: what the vault's manifest records about it, nothing guessed.
    public struct Item: Sendable, Hashable, Identifiable {
        /// Stays the same across a rename or move.
        public let uid: String
        public let name: String
        public let kind: EntryKind
        /// nil for the vault root.
        public let parent: String?
        /// Plaintext bytes (files).
        public let size: UInt64?
        /// Bytes of the file's sealed object in the vault's storage.
        public let storedSize: UInt64?
        /// ISO 8601 UTC as the manifest records it; parsed when shown (``modified``).
        public let mtime: String?
        /// The vault key version its current object is sealed under; 0 when none.
        public let keyVersion: UInt32
        /// The current object's generation (a random salt naming the content version, not a hash of it).
        public let generation: String?
        /// A symbolic link's target.
        public let target: String?

        public var id: String { uid }
        public var isDirectory: Bool { kind == .directory }

        /// The modification time the manifest records; nil when it records none or it doesn't parse.
        public var modified: Date? {
            guard let mtime, !mtime.isEmpty else { return nil }
            return (try? Date(mtime, strategy: .iso8601))
                ?? (try? Date(mtime, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }

        init(_ e: VaultEntry) {
            uid = e.uid
            name = e.name
            kind = e.kind
            parent = e.parent
            size = e.kind == .directory ? nil : e.size
            storedSize = e.kind == .file ? e.objectSize : nil
            mtime = e.mtime
            keyVersion = e.keyVersion
            generation = e.kind == .file ? e.generation : nil
            target = e.kind == .symlink ? e.target : nil
        }

        init(root uid: String) {
            self.uid = uid
            name = ""
            kind = .directory
            parent = nil
            size = nil
            storedSize = nil
            mtime = nil
            keyVersion = 0
            generation = nil
            target = nil
        }
    }

    /// What a folder holds: its own entries, and every file and folder below it with their plaintext bytes.
    public struct Totals: Sendable, Hashable {
        /// Entries directly in it.
        public var children = 0
        /// Files and links anywhere below it.
        public var files = 0
        /// Folders anywhere below it.
        public var folders = 0
        /// Plaintext bytes of every file below it.
        public var bytes: UInt64 = 0
    }

    public let rootUID: String
    /// Entries in the tree, root included.
    public var count: Int { items.count }

    private let items: [String: Item]
    private let childUIDs: [String: [String]]
    private let totalsByFolder: [String: Totals]
    /// Every entry but the root with its name folded for search (``foldedKey(_:)``), shallower entries first.
    private let searchKeys: [SearchKey]

    private struct SearchKey: Sendable {
        let uid: String
        let key: [UInt8]
    }

    /// The tree under `rootUID` from the engine's entries (any order). Trashed entries, tombstones, and anything not
    /// reachable from the root are left out.
    public init(rootUID: String, entries: [VaultEntry]) {
        var byParent: [String: [VaultEntry]] = [:]
        var root = Item(root: rootUID)
        for e in entries where !e.trashed && e.kind != .tombstone {
            if e.uid == rootUID {
                root = Item(e)
            } else if let parent = e.parent {
                byParent[parent, default: []].append(e)
            }
        }
        var items: [String: Item] = [rootUID: root]
        var children: [String: [String]] = [:]
        var order: [String] = [rootUID]
        var keys: [SearchKey] = []
        keys.reserveCapacity(entries.count)
        // Breadth first: search answers shallower entries first when it has more than it shows.
        var next = 0
        while next < order.count {
            let folder = order[next]
            next += 1
            guard let entries = byParent[folder] else { continue }
            var uids: [String] = []
            uids.reserveCapacity(entries.count)
            for e in entries where items[e.uid] == nil {
                items[e.uid] = Item(e)
                uids.append(e.uid)
                keys.append(SearchKey(uid: e.uid, key: Self.foldedKey(e.name)))
                if e.kind == .directory { order.append(e.uid) }
            }
            children[folder] = uids
        }
        // Children before their parents: every folder's totals from its own entries' and subfolders' totals.
        var totals: [String: Totals] = [:]
        for folder in order.reversed() {
            var t = Totals()
            for uid in children[folder] ?? [] {
                guard let item = items[uid] else { continue }
                t.children += 1
                if item.isDirectory {
                    let below = totals[uid] ?? Totals()
                    t.folders += 1 + below.folders
                    t.files += below.files
                    t.bytes &+= below.bytes
                } else {
                    t.files += 1
                    t.bytes &+= item.size ?? 0
                }
            }
            totals[folder] = t
        }
        self.rootUID = rootUID
        self.items = items
        childUIDs = children
        totalsByFolder = totals
        searchKeys = keys
    }

    /// Reads the whole working content from `vault` on the engine's queue (never the main actor or the cooperative
    /// pool): the state file only, no network. The caller must not keep `vault` (one engine per vault: Finder takes it).
    public static func load(from vault: Vault) async throws(VaultError) -> DesktopVaultTree {
        try await vault.perform { v throws(VaultError) in
            let root = try v.rootUID()
            var entries: [VaultEntry] = []
            if let entry = try v.stat(root) { entries.append(entry) }
            var queue = [root]
            while let folder = queue.popLast() {
                for e in try v.list(folder) where !e.trashed && e.kind != .tombstone {
                    entries.append(e)
                    if e.kind == .directory { queue.append(e.uid) }
                }
            }
            return DesktopVaultTree(rootUID: root, entries: entries)
        }
    }

    // MARK: reading

    public var root: Item { items[rootUID] ?? Item(root: rootUID) }

    public func item(_ uid: String) -> Item? { items[uid] }

    /// A folder's own entries (unordered); none for a file or an unknown uid.
    public func children(of folder: String) -> [Item] {
        (childUIDs[folder] ?? []).compactMap { items[$0] }
    }

    /// A folder's totals; nil for a file or an unknown uid.
    public func totals(of folder: String) -> Totals? {
        guard items[folder]?.isDirectory == true else { return nil }
        return totalsByFolder[folder] ?? Totals()
    }

    /// The folders from the root down to `uid` itself (the root first); empty for an unknown uid.
    public func ancestry(of uid: String) -> [Item] {
        var chain: [Item] = []
        var current: String? = uid
        while let u = current, let item = items[u], chain.count <= items.count {
            chain.append(item)
            current = item.parent
        }
        return chain.reversed()
    }

    /// Where an entry lives in the vault ("/Photos/2026/a.jpg"; "/" for the root), as a server vault's paths read.
    public func path(of uid: String) -> String {
        let names = ancestry(of: uid).dropFirst().map(\.name)
        return "/" + names.joined(separator: "/")
    }

    // MARK: search by name

    /// What a search found: the first ``items`` (at most the limit asked for, shallower entries chosen first, then
    /// ordered by name as Finder orders them) and how many entries matched in all.
    public struct SearchResult: Sendable, Equatable {
        public var items: [Item]
        public var total: Int

        public var isTruncated: Bool { total > items.count }
    }

    /// Entries whose name contains `query`, ignoring case and diacritics ("cafe" finds "Café", "RÉSUMÉ" finds
    /// "résumé"), over the whole vault; nil once `isCancelled` says so (it is asked every few thousand entries, so a
    /// superseded search stops at once). An empty query finds nothing. Runs on the calling thread: from the app, call
    /// ``searching(_:limit:)``.
    public func search(_ query: String, limit: Int = 1000, isCancelled: () -> Bool = { Task.isCancelled }) -> SearchResult? {
        let needle = Self.foldedKey(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return SearchResult(items: [], total: 0) }
        if isCancelled() { return nil }
        var picked: [String] = []
        var total = 0
        for (index, entry) in searchKeys.enumerated() {
            if index & 0xFFF == 0xFFF, isCancelled() { return nil }
            guard Self.contains(entry.key, needle) else { continue }
            total += 1
            if picked.count < limit { picked.append(entry.uid) }
        }
        if isCancelled() { return nil }
        let found = picked.compactMap { uid in items[uid].map { (item: $0, path: path(of: uid)) } }
            .sorted { a, b in
                let byName = a.item.name.localizedStandardCompare(b.item.name)
                return byName == .orderedSame ? a.path < b.path : byName == .orderedAscending
            }
        return SearchResult(items: found.map(\.item), total: total)
    }

    /// ``search(_:limit:isCancelled:)`` off the caller's actor; nil when the calling task was cancelled meanwhile.
    @concurrent
    public func searching(_ query: String, limit: Int = 1000) async -> SearchResult? {
        search(query, limit: limit)
    }

    /// A name as search compares it: case and diacritics folded, composed, as UTF-8.
    static func foldedKey(_ name: String) -> [UInt8] {
        Array(name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping.utf8)
    }

    private static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard needle.count <= haystack.count else { return false }
        return haystack.withUnsafeBytes { h in
            needle.withUnsafeBytes { n in memmem(h.baseAddress, h.count, n.baseAddress, n.count) != nil }
        }
    }
}
