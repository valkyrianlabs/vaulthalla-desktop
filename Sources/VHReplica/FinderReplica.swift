public import Foundation

/// What the File Provider extension asks of a domain's replica, whatever backs the vault: VHFinder's `VaultReplica` for
/// a vault on a server (the ws contract and the node's lanes), VHVaultEngine's `EngineReplica` for a Desktop-held vault
/// (vl-vaultfmt's engine over its bucket). The operation-level seam design/cloud-storage.md ("Wave 4 allowance") asked
/// for under the extension: enumeration with anchors, ranged fetches, conditional writes, rename, move, delete.
public protocol FinderReplica: Actor {
    var rootEntryID: Int64? { get async }
    var pinnedEntries: Set<Int64> { get async }
    func keepDownloaded(_ ids: [FinderItemID], _ keep: Bool) async throws(FinderError)
    func item(_ id: FinderItemID) async throws(FinderError) -> FinderItem
    func list(_ container: FinderItemID, page: EnumerationPage, pageSize: Int) async throws(FinderError)
        -> (items: [FinderItem], next: EnumerationPage?)
    func workingSet(page: EnumerationPage, pageSize: Int) async throws(FinderError) -> (items: [FinderItem], next: EnumerationPage?)
    var currentAnchor: SyncAnchor { get async }
    func changes(since anchor: SyncAnchor, limit: Int) async throws(FinderError) -> FinderChanges
    func fetch(_ id: FinderItemID, into directory: URL) async throws(FinderError) -> (url: URL, item: FinderItem)
    func fetchRange(_ id: FinderItemID, version: FinderItemVersion, minimal: Range<Int64>, alignment: Int64, strict: Bool,
                    into directory: URL) async throws(FinderError) -> FinderPartialFetch
    func create(_ template: FinderTemplate, contents: URL?, mayAlreadyExist: Bool) async throws(FinderError) -> FinderItem
    func modify(_ id: FinderItemID, base: FinderItemVersion, changes: FinderChangeset, failOnConflict: Bool)
        async throws(FinderError) -> FinderModified
    func delete(_ id: FinderItemID, base: FinderItemVersion, recursive: Bool) async throws(FinderError)
    func thumbnails(for ids: [FinderItemID], size: Int, each: @escaping @Sendable (FinderItemID, Data?, FinderError?) -> Void)
        async
    func close() async
}

extension FinderReplica {
    /// Names the replica never sends to the server: Finder's per-folder view settings.
    public static func isExcluded(name: String) -> Bool {
        name == ".DS_Store"
    }
}

/// What changed after an anchor (``FinderReplica/changes(since:limit:)``).
public struct FinderChanges: Hashable, Sendable {
    public var updated: [FinderItem]
    public var deleted: [FinderItemID]
    public var anchor: SyncAnchor
    public var moreComing: Bool
}

/// The outcome of a ranged fetch.
public struct FinderPartialFetch: Sendable {
    public var url: URL
    public var item: FinderItem
    /// The bytes written to `url`, at these offsets.
    public var range: Range<Int64>
}

/// What the system asks to create.
public struct FinderTemplate: Sendable {
    public var name: String
    public var parent: FinderItemID
    public var kind: FinderItemKind

    public init(name: String, parent: FinderItemID, kind: FinderItemKind) {
        self.name = name
        self.parent = parent
        self.kind = kind
    }
}

/// What changed locally.
public struct FinderChangeset: Sendable {
    public var name: String?
    public var parent: FinderItemID?
    /// The complete new contents.
    public var contents: URL?

    public init(name: String? = nil, parent: FinderItemID? = nil, contents: URL? = nil) {
        self.name = name
        self.parent = parent
        self.contents = contents
    }
}

public struct FinderModified: Sendable {
    /// The item as the server has it now.
    public var item: FinderItem
    /// The system should download the item's contents again: the server's version won over a conflicting edit.
    public var fetchContents: Bool
    /// Where the conflicting local edit went.
    public var conflictCopy: FinderItem?
}

// Public makers for the backends (the memberwise initializers are internal).
extension FinderChanges {
    public static func make(updated: [FinderItem], deleted: [FinderItemID], anchor: SyncAnchor, moreComing: Bool) -> Self {
        Self(updated: updated, deleted: deleted, anchor: anchor, moreComing: moreComing)
    }
}

extension FinderPartialFetch {
    public static func make(url: URL, item: FinderItem, range: Range<Int64>) -> Self { Self(url: url, item: item, range: range) }
}

extension FinderModified {
    public static func make(item: FinderItem, fetchContents: Bool, conflictCopy: FinderItem?) -> Self {
        Self(item: item, fetchContents: fetchContents, conflictCopy: conflictCopy)
    }
}

/// The File Provider domain of a Desktop-held vault (no server): `desktop-<vault uid>`. It has no `.`, so
/// ``VaultDomainID/init(identifier:)`` never takes it for a node's vault, and it carries neither `/` nor `:`.
public struct DesktopVaultDomainID: Hashable, Sendable, Codable, CustomStringConvertible {
    public static let prefix = "desktop-"
    public let vaultUid: String

    /// nil unless `vaultUid` is 26 lower-case base32 symbols.
    public init?(vaultUid: String) {
        let alphabet = Set("0123456789abcdefghjkmnpqrstvwxyz")
        guard vaultUid.count == 26, vaultUid.allSatisfy(alphabet.contains) else { return nil }
        self.vaultUid = vaultUid
    }

    public init?(identifier: String) {
        guard identifier.hasPrefix(Self.prefix) else { return nil }
        self.init(vaultUid: String(identifier.dropFirst(Self.prefix.count)))
    }

    public var identifier: String { Self.prefix + vaultUid }
    public var description: String { identifier }

    /// What Finder shows in its sidebar: `<vault> · This Mac` (the vault has no server to name).
    public static func displayName(vault: String) -> String {
        VaultDomain.displayName(vault: vault, node: "Managed Storage", vaultID: 0)
    }
}
