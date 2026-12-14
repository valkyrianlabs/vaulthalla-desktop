public import Foundation
public import VHCore

/// The result of `account.check`.
public struct OnePasswordAccountStatus: Sendable, Equatable, Decodable {
    public let account: String
    public let connected: Bool
    public let vaultCount: Int

    public init(account: String, connected: Bool, vaultCount: Int) {
        self.account = account
        self.connected = connected
        self.vaultCount = vaultCount
    }

    enum CodingKeys: String, CodingKey {
        case account, connected
        case vaultCount = "vault_count"
    }
}

/// The 1Password vault holding the backups (`Vaulthalla` by default).
public struct OnePasswordVault: Sendable, Equatable, Decodable {
    public let id: String
    public let title: String
    /// True when `vault.ensure` had to create it.
    public let created: Bool

    public init(id: String, title: String, created: Bool) {
        self.id = id
        self.title = title
        self.created = created
    }

    enum CodingKeys: String, CodingKey {
        case id = "vault_id"
        case title, created
    }
}

/// One key version as 1Password stores it: number, key check, state and attestation, never the key.
public struct StoredKeyVersion: Sendable, Equatable, Hashable, Decodable {
    public enum State: Sendable, Equatable, Hashable {
        case current, needed, retired
        case other(String)

        init(_ raw: String?) {
            switch raw {
            case "current": self = .current
            case "needed": self = .needed
            case "retired": self = .retired
            default: self = .other(raw ?? "")
            }
        }
    }

    public let version: Int
    public let keyCheck: String
    public let state: State
    /// The node's attestation of the version; nil for a version backed up without one (it can only be salvaged).
    public let attestation: KeyAttestation?

    public init(version: Int, keyCheck: String, state: State, attestation: KeyAttestation? = nil) {
        self.version = version
        self.keyCheck = keyCheck
        self.state = state
        self.attestation = attestation
    }

    enum CodingKeys: String, CodingKey {
        case version, state, attestation
        case keyCheck = "key_check"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        keyCheck = try c.decode(String.self, forKey: .keyCheck)
        state = State(try c.decodeIfPresent(String.self, forKey: .state))
        attestation = try c.decodeIfPresent(KeyAttestation.self, forKey: .attestation)
    }

    /// The version carries an attestation the daemon could verify (a malformed one counts as none).
    public var isAttested: Bool { attestation?.isWellFormed == true }
}

/// What 1Password holds for one Vaulthalla vault: identifiers and key checks only. Desktop stores just `itemID`.
public struct BackupItem: Sendable, Equatable, Identifiable, Decodable {
    public var id: String { itemID }
    public let itemID: String
    /// The 1Password vault the item is in.
    public let onePasswordVaultID: String
    public let title: String
    public let nodeID: String
    public let nodeName: String
    /// The Vaulthalla vault's id.
    public let vaultUUID: String
    public let vaultName: String
    public let currentVersion: Int
    public let keyCheck: String
    /// Newest first.
    public let versions: [StoredKeyVersion]
    public let updatedAt: Date?
    public let backedUpAt: Date?
    /// Inconsistencies the helper found in the item (hand edits, damage). Non-empty means `mismatch`.
    public let issues: [String]
    /// Other nodes holding the same vault whose backups this item records too (a server's mirrors): the item is then
    /// the vault's one canonical item, under its core's identity (`nodeID`, `vaultUUID`).
    public let placements: [BackupPlacement]

    public init(
        itemID: String, onePasswordVaultID: String, title: String = "", nodeID: String, nodeName: String = "",
        vaultUUID: String, vaultName: String = "", currentVersion: Int, keyCheck: String,
        versions: [StoredKeyVersion], updatedAt: Date? = nil, backedUpAt: Date? = nil, issues: [String] = [],
        placements: [BackupPlacement] = []
    ) {
        self.itemID = itemID
        self.onePasswordVaultID = onePasswordVaultID
        self.title = title
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.vaultUUID = vaultUUID
        self.vaultName = vaultName
        self.currentVersion = currentVersion
        self.keyCheck = keyCheck
        self.versions = versions
        self.updatedAt = updatedAt
        self.backedUpAt = backedUpAt
        self.issues = issues
        self.placements = placements
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case onePasswordVaultID = "vault_id"
        case placements
        case title
        case nodeID = "node_id"
        case nodeName = "node_name"
        case vaultUUID = "vault_uuid"
        case vaultName = "vault_name"
        case currentVersion = "current_version"
        case keyCheck = "key_check"
        case versions
        case updatedAt = "updated_at"
        case backedUpAt = "backed_up_at"
        case issues
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try c.decode(String.self, forKey: .itemID)
        onePasswordVaultID = try c.decode(String.self, forKey: .onePasswordVaultID)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        nodeID = try c.decode(String.self, forKey: .nodeID)
        nodeName = try c.decodeIfPresent(String.self, forKey: .nodeName) ?? ""
        vaultUUID = try c.decode(String.self, forKey: .vaultUUID)
        vaultName = try c.decodeIfPresent(String.self, forKey: .vaultName) ?? ""
        currentVersion = try c.decode(Int.self, forKey: .currentVersion)
        keyCheck = try c.decode(String.self, forKey: .keyCheck)
        versions = try c.decodeIfPresent([StoredKeyVersion].self, forKey: .versions) ?? []
        // Lenient: backed_up_at is an item field a user could edit; a bad value must not break the whole list.
        updatedAt = parseTimestamp(try c.decodeIfPresent(String.self, forKey: .updatedAt))
        backedUpAt = parseTimestamp(try c.decodeIfPresent(String.self, forKey: .backedUpAt))
        issues = try c.decodeIfPresent([String].self, forKey: .issues) ?? []
        placements = try c.decodeIfPresent([BackupPlacement].self, forKey: .placements) ?? []
    }

    public func version(_ number: Int) -> StoredKeyVersion? {
        versions.first { $0.version == number }
    }

    /// Whether the item backs up `vaultUUID` on `nodeID`: as its own identity, or as a recorded placement.
    public func records(nodeID: String, vaultUUID: String) -> Bool {
        (self.nodeID == nodeID && self.vaultUUID == vaultUUID) || placement(nodeID: nodeID, vaultUUID: vaultUUID) != nil
    }

    public func placement(nodeID: String, vaultUUID: String) -> BackupPlacement? {
        placements.first { $0.nodeID == nodeID && $0.vaultUUID == vaultUUID }
    }

    /// The item as `vaultUUID` on `nodeID` sees it: itself for its own identity; for a recorded placement, the versions
    /// that node recorded with its own key checks and attestations (the helper verified each against the item's key
    /// over that node's vault id; a check that doesn't verify is one of `issues`), each version's state for that node,
    /// and that node's current version. nil when the item doesn't record that node's vault.
    public func view(nodeID: String, vaultUUID: String) -> BackupItem? {
        if self.nodeID == nodeID && self.vaultUUID == vaultUUID { return self }
        guard let p = placement(nodeID: nodeID, vaultUUID: vaultUUID) else { return nil }
        let versions = p.versions.map { recorded in
            StoredKeyVersion(version: recorded.version, keyCheck: recorded.keyCheck, state: recorded.state,
                             attestation: recorded.attestation)
        }
        return BackupItem(
            itemID: itemID, onePasswordVaultID: onePasswordVaultID, title: title, nodeID: p.nodeID,
            nodeName: p.nodeName, vaultUUID: p.vaultUUID, vaultName: vaultName, currentVersion: p.currentVersion,
            keyCheck: p.keyCheck, versions: versions, updatedAt: updatedAt, backedUpAt: p.backedUpAt,
            issues: issues + p.issues)
    }
}

/// One other node's record in a canonical item (`placements`): that node's own vault id, its key checks over it and its
/// attestations, for the keys the item stores once. Never key values.
public struct BackupPlacement: Sendable, Equatable, Decodable {
    public let nodeID: String
    public let nodeName: String
    /// That node's numeric vault id (its key checks bind it).
    public let vaultUUID: String
    /// That node's current version when it last backed up.
    public let currentVersion: Int
    public let keyCheck: String
    /// The versions that node needs, newest first.
    public let needed: [Int]
    /// Newest first: that node's check and attestation of each, with its state for that node.
    public let versions: [StoredKeyVersion]
    public let backedUpAt: Date?
    public let issues: [String]

    public init(nodeID: String, nodeName: String = "", vaultUUID: String, currentVersion: Int, keyCheck: String,
                needed: [Int] = [], versions: [StoredKeyVersion], backedUpAt: Date? = nil, issues: [String] = []) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.vaultUUID = vaultUUID
        self.currentVersion = currentVersion
        self.keyCheck = keyCheck
        self.needed = needed
        self.versions = versions
        self.backedUpAt = backedUpAt
        self.issues = issues
    }

    enum CodingKeys: String, CodingKey {
        case nodeID = "node_id"
        case nodeName = "node_name"
        case vaultUUID = "vault_uuid"
        case currentVersion = "current_version"
        case keyCheck = "key_check"
        case needed, versions, issues
        case backedUpAt = "backed_up_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodeID = try c.decode(String.self, forKey: .nodeID)
        nodeName = try c.decodeIfPresent(String.self, forKey: .nodeName) ?? ""
        vaultUUID = try c.decode(String.self, forKey: .vaultUUID)
        currentVersion = try c.decode(Int.self, forKey: .currentVersion)
        keyCheck = try c.decodeIfPresent(String.self, forKey: .keyCheck) ?? ""
        needed = try c.decodeIfPresent([Int].self, forKey: .needed) ?? []
        versions = try c.decodeIfPresent([StoredKeyVersion].self, forKey: .versions) ?? []
        backedUpAt = parseTimestamp(try c.decodeIfPresent(String.self, forKey: .backedUpAt))
        issues = try c.decodeIfPresent([String].self, forKey: .issues) ?? []
    }
}

/// A node and vault a placement-aware request is for: the vault's canonical placement (its core), or the placement a
/// reveal is for.
public struct PlacementRef: Sendable, Hashable {
    public var nodeID: String
    public var nodeName: String
    public var vaultUUID: String
    public var vaultName: String

    public init(nodeID: String, nodeName: String, vaultUUID: String, vaultName: String) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.vaultUUID = vaultUUID
        self.vaultName = vaultName
    }
}

func parseTimestamp(_ text: String?) -> Date? {
    guard let text, !text.isEmpty else { return nil }
    return try? Date(text, strategy: .iso8601)
}

/// A key version with its key, going to 1Password (`upsert`) or coming back (`reveal`).
public struct KeyVersion: Sendable {
    public let version: Int
    public let key: SecretBytes
    public let keyCheck: String
    /// The daemon still needs this version to decrypt files.
    public let needed: Bool
    /// The node's attestation, passed through unchanged (nil: not attested).
    public let attestation: KeyAttestation?

    public init(version: Int, key: SecretBytes, keyCheck: String, needed: Bool, attestation: KeyAttestation? = nil) {
        self.version = version
        self.key = key
        self.keyCheck = keyCheck
        self.needed = needed
        self.attestation = attestation
    }
}

/// Everything `item.upsert` needs for one (node, vault).
public struct BackupUpsert: Sendable {
    /// The 1Password vault (from `ensureVault`).
    public var onePasswordVaultID: String
    public var nodeID: String
    public var nodeName: String
    public var vaultUUID: String
    public var vaultName: String
    public var currentVersion: Int
    /// The daemon's export: the current key and every version still needed.
    public var versions: [KeyVersion]
    /// The vault's canonical placement (its core) when this node holds another placement of it whose lineage was
    /// verified: the helper records the versions in the core's item for this node when that item already holds every
    /// one of them, byte for byte (``BackupUpsertOutcome/inCanonicalItem``), and otherwise stores them in this node's
    /// own item. It never adds a version to the core's item or moves its current version.
    public var canonical: PlacementRef?

    public init(
        onePasswordVaultID: String, nodeID: String, nodeName: String, vaultUUID: String, vaultName: String,
        currentVersion: Int, versions: [KeyVersion], canonical: PlacementRef? = nil
    ) {
        self.onePasswordVaultID = onePasswordVaultID
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.vaultUUID = vaultUUID
        self.vaultName = vaultName
        self.currentVersion = currentVersion
        self.versions = versions
        self.canonical = canonical
    }
}

/// What 1Password holds after an upsert, read back by the helper. Confirm the export to the daemon
/// (`vault.keys.export.confirm`) with `currentVersion` and `keyCheck` from here, not from the request.
public struct BackupUpsertOutcome: Sendable, Equatable, Decodable {
    public let itemID: String
    public let onePasswordVaultID: String
    public let created: Bool
    /// False when 1Password already held exactly this (nothing was written).
    public let written: Bool
    public let currentVersion: Int
    public let keyCheck: String
    public let storedVersions: [StoredKeyVersion]
    public let updatedAt: Date?
    /// For an upsert sent with `canonical`: true when it was recorded in the core's item (which already held every
    /// version sent, byte for byte), false when the keys went to this node's own item instead (the core's item lacked
    /// some). False for every upsert without `canonical`.
    public let inCanonicalItem: Bool

    public init(
        itemID: String, onePasswordVaultID: String, created: Bool, written: Bool, currentVersion: Int, keyCheck: String,
        storedVersions: [StoredKeyVersion], updatedAt: Date?, inCanonicalItem: Bool = false
    ) {
        self.itemID = itemID
        self.onePasswordVaultID = onePasswordVaultID
        self.created = created
        self.written = written
        self.currentVersion = currentVersion
        self.keyCheck = keyCheck
        self.storedVersions = storedVersions
        self.updatedAt = updatedAt
        self.inCanonicalItem = inCanonicalItem
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case onePasswordVaultID = "vault_id"
        case created, written
        case currentVersion = "current_version"
        case keyCheck = "key_check"
        case storedVersions = "stored_versions"
        case updatedAt = "updated_at"
        case inCanonicalItem = "in_canonical"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try c.decode(String.self, forKey: .itemID)
        onePasswordVaultID = try c.decode(String.self, forKey: .onePasswordVaultID)
        created = try c.decode(Bool.self, forKey: .created)
        written = try c.decode(Bool.self, forKey: .written)
        currentVersion = try c.decode(Int.self, forKey: .currentVersion)
        keyCheck = try c.decode(String.self, forKey: .keyCheck)
        storedVersions = try c.decode([StoredKeyVersion].self, forKey: .storedVersions)
        updatedAt = parseTimestamp(try c.decodeIfPresent(String.self, forKey: .updatedAt))
        inCanonicalItem = try c.decodeIfPresent(Bool.self, forKey: .inCanonicalItem) ?? false
    }
}

/// Attestations to add to versions an item already holds (`item.attest`): metadata only, no key travels. Each version
/// names the key check the attestation signs; the helper writes nothing unless the item stores that version under that
/// check, and never replaces a well-formed attestation the item already has.
public struct AttestationUpdate: Sendable, Equatable {
    public struct Version: Sendable, Equatable {
        public let version: Int
        public let keyCheck: String
        public let attestation: KeyAttestation

        public init(version: Int, keyCheck: String, attestation: KeyAttestation) {
            self.version = version
            self.keyCheck = keyCheck
            self.attestation = attestation
        }
    }

    public var onePasswordVaultID: String
    public var itemID: String
    /// The item's node and vault (`vh_node_id`, `vh_vault_id`), checked again by the helper.
    public var nodeID: String
    public var vaultUUID: String
    public var versions: [Version]

    public init(onePasswordVaultID: String, itemID: String, nodeID: String, vaultUUID: String, versions: [Version]) {
        self.onePasswordVaultID = onePasswordVaultID
        self.itemID = itemID
        self.nodeID = nodeID
        self.vaultUUID = vaultUUID
        self.versions = versions
    }
}

/// What the item holds after `item.attest`, read back. `stored` got the attestation sent; `kept` already had a
/// well-formed one of their own, which stayed.
public struct AttestationUpdateOutcome: Sendable, Equatable, Decodable {
    public let itemID: String
    public let onePasswordVaultID: String
    public let written: Bool
    public let stored: [Int]
    public let kept: [Int]
    public let storedVersions: [StoredKeyVersion]

    public init(itemID: String, onePasswordVaultID: String, written: Bool, stored: [Int], kept: [Int],
                storedVersions: [StoredKeyVersion]) {
        self.itemID = itemID
        self.onePasswordVaultID = onePasswordVaultID
        self.written = written
        self.stored = stored
        self.kept = kept
        self.storedVersions = storedVersions
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case onePasswordVaultID = "vault_id"
        case written, stored, kept
        case storedVersions = "stored_versions"
    }
}

/// `item.reconcile`: records an older item that backs up one node's copy on its own in the vault's canonical item. The
/// helper writes only when the canonical item already holds every version of the older item with identical key bytes
/// (it never adds a key version to the canonical item); the older item is never changed.
public struct ReconcileRequest: Sendable, Equatable {
    public var onePasswordVaultID: String
    /// The canonical item.
    public var itemID: String
    /// The older item.
    public var fromItemID: String

    public init(onePasswordVaultID: String, itemID: String, fromItemID: String) {
        self.onePasswordVaultID = onePasswordVaultID
        self.itemID = itemID
        self.fromItemID = fromItemID
    }
}

/// What the canonical item holds for the older item's node afterwards, read back. `covered` means every version of
/// the older item is in the canonical item, byte for byte, with that node's key check: only then may the person be
/// told the older item can be archived. Not covered (nothing written) when the canonical item lacks versions of it
/// (`missing`: it is a separate backup), or the older item looks damaged (`reason`). Two items that disagree about a
/// version's key are refused (`version_conflict`), not answered.
public struct ReconcileOutcome: Sendable, Equatable, Decodable {
    public let itemID: String
    public let fromItemID: String
    public let written: Bool
    public let covered: Bool
    /// Versions of the older item the canonical item doesn't hold.
    public let missing: [Int]
    /// Why the older item wasn't recorded, when it wasn't.
    public let reason: String?

    public init(itemID: String, fromItemID: String, written: Bool, covered: Bool, missing: [Int] = [],
                reason: String? = nil) {
        self.itemID = itemID
        self.fromItemID = fromItemID
        self.written = written
        self.covered = covered
        self.missing = missing
        self.reason = reason
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case fromItemID = "from_item_id"
        case written, covered, missing, reason
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try c.decode(String.self, forKey: .itemID)
        fromItemID = try c.decode(String.self, forKey: .fromItemID)
        written = try c.decode(Bool.self, forKey: .written)
        covered = try c.decode(Bool.self, forKey: .covered)
        missing = try c.decodeIfPresent([Int].self, forKey: .missing) ?? []
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }
}

/// Key material read back from 1Password, for restore and export only (D7).
public struct RevealedKeys: Sendable {
    public let itemID: String
    public let onePasswordVaultID: String
    public let nodeID: String
    public let vaultUUID: String
    public let currentVersion: Int
    /// Newest first (or in the order requested).
    public let versions: [KeyVersion]

    public init(
        itemID: String, onePasswordVaultID: String, nodeID: String, vaultUUID: String, currentVersion: Int,
        versions: [KeyVersion]
    ) {
        self.itemID = itemID
        self.onePasswordVaultID = onePasswordVaultID
        self.nodeID = nodeID
        self.vaultUUID = vaultUUID
        self.currentVersion = currentVersion
        self.versions = versions
    }
}

/// The reveal result as decoded from the redacted line; keys are attached from `ResponseLine.secrets`.
struct WireReveal: Decodable {
    struct Version: Decodable {
        let version: Int
        let keyCheck: String
        let state: String?
        let attestation: KeyAttestation?

        enum CodingKeys: String, CodingKey {
            case version, state, attestation
            case keyCheck = "key_check"
        }
    }

    let itemID: String
    let vaultID: String
    let nodeID: String
    let vaultUUID: String
    let currentVersion: Int
    let versions: [Version]

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case vaultID = "vault_id"
        case nodeID = "node_id"
        case vaultUUID = "vault_uuid"
        case currentVersion = "current_version"
        case versions
    }
}

struct WireItems: Decodable {
    let items: [BackupItem]
}
