import Foundation
public import VHContract
public import VHCore
public import VHNodes
public import VHOnePassword

extension DaemonKeyStatus {
    /// The daemon's `vault.keys.status` entry for one vault.
    public init(_ status: WsModel.VaultKeyStatus) {
        let current = Int(status.version)
        var needed: [Int] = []
        var checks: [Int: String] = [:]
        var attestations: [Int: KeyAttestation] = [:]
        if let attestation = status.attestation { attestations[current] = KeyAttestation(attestation) }
        for version in status.neededVersions {
            if let attestation = version.attestation { attestations[Int(version.version)] = KeyAttestation(attestation) }
            guard Int(version.version) != current else { continue }
            needed.append(Int(version.version))
            if let check = version.keyCheck { checks[Int(version.version)] = check }
        }
        self.init(
            vaultUUID: String(status.vaultID), version: current, exportedVersion: status.exportedVersion.map(Int.init),
            exportedAt: status.exportedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            keyCheck: status.keyCheck, rotationInProgress: status.rotationInProgress, neededVersions: needed,
            neededKeyChecks: checks, keyAvailable: status.keyAvailable, unavailableReason: status.unavailableReason,
            unavailableDetail: status.unavailableDetail, missingVersions: status.missingVersions.map(Int.init),
            attestations: attestations
        )
    }
}

/// A paired node as key backup sees it.
public struct KeyBackupNode: Sendable, Identifiable {
    public let id: NodeID
    /// The node id written into 1Password (`vh_node_id`): the server's node id, stable across removing and adding
    /// the node again; this Mac's id for it only when the server never said.
    public let backupID: String
    public let name: String
    public let transport: any NodeTransport

    public init(node: Node, transport: any NodeTransport) {
        id = node.id
        backupID = node.serverNodeID ?? node.id.rawValue
        name = node.displayName
        self.transport = transport
    }

    public init(id: NodeID, backupID: String, name: String, transport: any NodeTransport) {
        self.id = id
        self.backupID = backupID
        self.name = name
        self.transport = transport
    }
}

/// One (node, vault) of the Recovery Keys table.
public struct VaultKeyRow: Identifiable, Sendable, Equatable {
    public var id: String { "\(nodeID.rawValue)/\(vaultID)" }
    public let nodeID: NodeID
    public let nodeName: String
    public let backupNodeID: String
    public let vaultID: Int64
    public let vaultName: String
    /// A deleted vault within its key retention window.
    public let deleted: Bool
    public let daemon: DaemonKeyStatus
    /// The 1Password item backing this vault, when 1Password was read and holds one.
    public let item: BackupItem?
    public let status: BackupStatus
    /// False until 1Password's items were read: `status` then rests on the node's own record of confirmed backups.
    public let onePasswordChecked: Bool
    /// The vault's last key salvage on the node (`last_salvage`), if any.
    public let lastSalvage: WsModel.VaultKeySalvageReport?
    /// How this node's copy relates to other paired nodes' copies of the same vault (``VaultLineage``).
    public let link: PlacementLink
    /// For a verified mirror: its core's item, the vault's one item (nil until 1Password was read and holds one).
    /// `item` is then that item as this node sees it, once it records this node.
    public let canonicalItem: BackupItem?
    /// For a verified mirror: items that back up this node's copy on their own (one item per node, as earlier versions
    /// wrote them). Never changed or removed by Desktop; recorded in the core's item by a backup.
    public let olderItems: [BackupItem]

    public init(
        nodeID: NodeID, nodeName: String, backupNodeID: String, vaultID: Int64, vaultName: String, deleted: Bool,
        daemon: DaemonKeyStatus, item: BackupItem?, status: BackupStatus, onePasswordChecked: Bool,
        lastSalvage: WsModel.VaultKeySalvageReport? = nil, link: PlacementLink = .alone,
        canonicalItem: BackupItem? = nil, olderItems: [BackupItem] = []
    ) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.backupNodeID = backupNodeID
        self.vaultID = vaultID
        self.vaultName = vaultName
        self.deleted = deleted
        self.daemon = daemon
        self.item = item
        self.status = status
        self.onePasswordChecked = onePasswordChecked
        self.lastSalvage = lastSalvage
        self.link = link
        self.canonicalItem = canonicalItem
        self.olderItems = olderItems
    }

    /// The same row with what 1Password holds now (after a reconcile, for example).
    public func with(items: [BackupItem]) -> VaultKeyRow {
        let found = VaultKeyRows.items(for: link, backupNodeID: backupNodeID, vaultUUID: daemon.vaultUUID, in: items)
        return VaultKeyRow(
            nodeID: nodeID, nodeName: nodeName, backupNodeID: backupNodeID, vaultID: vaultID, vaultName: vaultName,
            deleted: deleted, daemon: daemon, item: found.item,
            status: BackupStatus.evaluate(daemon: daemon, item: found.item), onePasswordChecked: true,
            lastSalvage: lastSalvage, link: link, canonicalItem: found.canonical, olderItems: found.older)
    }

    // MARK: One item per vault

    /// This node's copy as the core's item records it, for the helper's per-placement reveal: non-nil only when
    /// `item` is the core's item seen as this node.
    public var placementRef: PlacementRef? {
        guard let item, let canonicalItem, item.itemID == canonicalItem.itemID,
              canonicalItem.placement(nodeID: backupNodeID, vaultUUID: String(vaultID)) != nil else { return nil }
        return PlacementRef(nodeID: backupNodeID, nodeName: nodeName, vaultUUID: String(vaultID), vaultName: vaultName)
    }

    /// Whether the core's item covers an older item of this node: every version the older item holds is recorded for
    /// this node in the core's item under the same key check (each verified by the helper against the stored key over
    /// this node's vault id, in both items). Only then may the person be told they can archive it.
    public func coverage(of older: BackupItem) -> OlderItemCoverage {
        guard let canonicalItem, let recorded = canonicalItem.placement(nodeID: backupNodeID, vaultUUID: String(vaultID)),
              canonicalItem.issues.isEmpty, recorded.issues.isEmpty
        else { return .notRecorded }
        let missing = older.versions.filter { version in
            recorded.versions.first { $0.version == version.version }?.keyCheck != version.keyCheck
                || canonicalItem.version(version.version) == nil
        }.map(\.version)
        return missing.isEmpty ? .covered(by: canonicalItem) : .missing(versions: missing.sorted(by: >))
    }

    /// Older items the core's item doesn't cover yet: a backup records them there (when the core's item exists).
    public var uncoveredOlderItems: [BackupItem] {
        olderItems.filter { if case .covered = coverage(of: $0) { false } else { true } }
    }

    /// Counts toward "N vault keys need backup": a missing or stale backup, or a rotation's key not stored yet.
    public var needsBackup: Bool {
        switch status {
        case .needsBackup: true
        case .rotating(let missing): !missing.isEmpty
        default: false
        }
    }

    /// How sure a restore from 1Password is: guaranteed when every version the node needs is in 1Password and has an
    /// attestation the node can verify, 1Password's own or, where the backup has none, the node's record of it
    /// (``importAttestation(_:stored:)``); the daemon then restores it as the vault's own. Best effort otherwise: a
    /// version with neither can't be proven to be the vault's key, so only a salvage can use it. nil without a backup
    /// to judge.
    public var recoveryAssurance: RecoveryAssurance? {
        guard let item, item.vaultUUID == daemon.vaultUUID else { return nil }
        // A backup that disagrees with the node (or looks damaged) guarantees nothing.
        if case .mismatch = status { return nil }
        let required = daemon.requiredVersions
        let held = required.compactMap { item.version($0) }
        guard !held.isEmpty else { return nil }
        let unattested = required.filter { version in
            guard let stored = item.version(version) else { return true }
            return importAttestation(version, stored: stored.attestation).source == .none
        }
        return unattested.isEmpty ? .guaranteed : .bestEffort(unattestedVersions: unattested)
    }

    // MARK: Attestations

    /// The node's recorded attestation of `version`, when it is well-formed. It comes from this row's own status
    /// entry, so it is for this vault, and is looked up by version: never another vault's or another version's.
    public func nodeAttestation(_ version: Int) -> KeyAttestation? {
        guard daemon.vaultUUID == String(vaultID), let attestation = daemon.attestations[version],
              attestation.isWellFormed else { return nil }
        return attestation
    }

    /// The attestation a restore sends for `version`, given the one 1Password stored with it: 1Password's when it is
    /// well-formed (never replaced), otherwise the node's own record of it (backups made before the node recorded
    /// attestations), otherwise what 1Password has (nothing, or a malformed one: the version needs salvage). Safe to
    /// fill in: the attestation is the node's public signature over its id, the vault, the version and the key check,
    /// and the daemon recomputes the check from the key sent and verifies the signature itself.
    public func importAttestation(_ version: Int, stored: KeyAttestation?) -> (attestation: KeyAttestation?, source: AttestationSource) {
        if let stored, stored.isWellFormed { return (stored, .backup) }
        if let node = nodeAttestation(version) { return (node, .node) }
        return (stored, .none)
    }

    /// The versions a restore sends: those the node needs (or reports missing) that 1Password holds, newest first.
    public var restoreVersions: [Int] {
        guard let item else { return [] }
        let wanted = Set(daemon.requiredVersions + daemon.missingVersions)
        return item.versions.map(\.version).filter { wanted.contains($0) }.sorted(by: >)
    }

    /// Where a restore takes each version's attestation from, newest first.
    public var attestationSources: [(version: Int, source: AttestationSource)] {
        restoreVersions.map { version in
            (version, importAttestation(version, stored: item?.version(version)?.attestation).source)
        }
    }

    /// Needed versions 1Password holds without a well-formed attestation while the node has one for the same key
    /// (its key check equals 1Password's), newest first. A sync stores them in the item (``attestationUpdate(versions:in:)``,
    /// metadata only), so the backup restores on its own even if the node's records are lost later.
    public var attestationsToStore: [Int] {
        guard let item, item.vaultUUID == daemon.vaultUUID, item.issues.isEmpty else { return [] }
        // A mirror's attestations go into its core's item only; an older per-node item is never written to.
        if canonicalItem != nil, placementRef == nil { return [] }
        if case .mismatch = status { return [] }
        var checks = daemon.neededKeyChecks
        if let check = daemon.keyCheck { checks[daemon.version] = check }
        return daemon.requiredVersions.filter { version in
            guard let stored = item.version(version), stored.attestation?.isWellFormed != true,
                  nodeAttestation(version) != nil else { return false }
            return checks[version] == stored.keyCheck
        }
    }

    /// Needed versions 1Password holds that no restore could prove: no well-formed attestation in 1Password, and none
    /// recorded on the node (it never unsealed them on a release that records attestations). Newest first.
    public var unattestedVersions: [Int] {
        attestationSources.filter { $0.source == .none && daemon.requiredVersions.contains($0.version) }.map(\.version)
    }

    /// Of ``unattestedVersions``, those the node can still read: backing up again exports them, and the node records
    /// an attestation as it reads them. The only case "Back Up Again" is for.
    public var unattestedButReadable: [Int] {
        var readable = Set(daemon.neededKeyChecks.keys)
        if daemon.keyCheck != nil { readable.insert(daemon.version) }
        return unattestedVersions.filter { readable.contains($0) }
    }

    /// `item.attest` for `versions`: the node's attestation of each, with the key check 1Password stores for it (the
    /// helper refuses a version stored under another check). nil when there is nothing to send.
    public func attestationUpdate(versions: [Int], in vault: OnePasswordVault) -> AttestationUpdate? {
        guard let item else { return nil }
        let entries = versions.compactMap { version -> AttestationUpdate.Version? in
            guard let stored = item.version(version), let attestation = nodeAttestation(version) else { return nil }
            return .init(version: version, keyCheck: stored.keyCheck, attestation: attestation)
        }
        guard !entries.isEmpty else { return nil }
        return AttestationUpdate(onePasswordVaultID: vault.id, itemID: item.itemID, nodeID: backupNodeID,
                                 vaultUUID: String(vaultID), versions: entries)
    }

    /// A sync has something to do: the status wants keys stored or the backup recorded, or 1Password lacks
    /// attestations the node has.
    public var wantsSync: Bool {
        status.wantsSync || !attestationsToStore.isEmpty || (canonicalItem != nil && !uncoveredOlderItems.isEmpty)
    }

    /// The badge's count: everything that needs a person, never an offline node.
    public var needsAttention: Bool {
        status != .unknown && status.needsAttention && status != .backedUp(confirmed: false)
    }
}

/// Whether the core's item covers an older per-node item of a mirror.
public enum OlderItemCoverage: Sendable, Equatable {
    /// Every version of the older item is in `by`, recorded for this node: it can be archived in 1Password.
    case covered(by: BackupItem)
    /// The core's item lacks these versions of it (or records them under other checks): keep it.
    case missing(versions: [Int])
    /// The core's item doesn't record this node yet (or there is none): keep it.
    case notRecorded
}

public enum RecoveryAssurance: Sendable, Equatable {
    case guaranteed
    /// These needed versions are missing from 1Password or have no attestation, in 1Password or on the node (newest
    /// first).
    case bestEffort(unattestedVersions: [Int])
}

/// Where a restore takes a version's attestation from.
public enum AttestationSource: Sendable, Equatable {
    /// 1Password's copy carries a well-formed one.
    case backup
    /// 1Password's has none (or a malformed one); the node's own record for this vault and version fills it in.
    case node
    /// Neither: the node can't prove the key is the vault's, so only a salvage can use it.
    case none
}

public enum VaultKeyRows {
    /// One node's answers: its key statuses and, when it was asked, its mirror relationships.
    public struct NodeKeys: Sendable {
        public let node: KeyBackupNode
        public let statuses: [WsModel.VaultKeyStatus]
        public let mirrors: MirrorMembership?

        public init(node: KeyBackupNode, statuses: [WsModel.VaultKeyStatus], mirrors: MirrorMembership? = nil) {
            self.node = node
            self.statuses = statuses
            self.mirrors = mirrors
        }
    }

    /// The rows of one node's vaults, on their own (no other node's copies considered).
    public static func rows(node: KeyBackupNode, statuses: [WsModel.VaultKeyStatus], items: [BackupItem]?) -> [VaultKeyRow] {
        rows([NodeKeys(node: node, statuses: statuses)], items: items)
    }

    /// The rows of every node's vaults, with each copy's link to the other nodes' copies of the same vault
    /// (``VaultLineage``). `items` nil means 1Password wasn't read: statuses then come from the node's own record
    /// (``recordStatus(_:)``).
    public static func rows(_ nodes: [NodeKeys], items: [BackupItem]?) -> [VaultKeyRow] {
        let links = VaultLineage.links(nodes.flatMap { keys in
            keys.statuses.map {
                VaultLineage.Placement(key: PlacementKey(nodeID: keys.node.id, vaultID: $0.vaultID),
                                       backupNodeID: keys.node.backupID, nodeName: keys.node.name, status: $0,
                                       mirrors: keys.mirrors)
            }
        })
        return nodes.flatMap { keys in
            let node = keys.node
            return keys.statuses.map { status in
                let daemon = DaemonKeyStatus(status)
                let link = links[PlacementKey(nodeID: node.id, vaultID: status.vaultID)] ?? .alone
                let found = items.map {
                    Self.items(for: link, backupNodeID: node.backupID, vaultUUID: daemon.vaultUUID, in: $0)
                }
                let evaluated = items == nil ? recordStatus(daemon) : BackupStatus.evaluate(daemon: daemon, item: found?.item)
                return VaultKeyRow(
                    nodeID: node.id, nodeName: node.name, backupNodeID: node.backupID, vaultID: status.vaultID,
                    vaultName: status.vaultName, deleted: status.deleted, daemon: daemon, item: found?.item,
                    status: evaluated, onePasswordChecked: items != nil, lastSalvage: status.lastSalvage, link: link,
                    canonicalItem: found?.canonical, olderItems: found?.older ?? [])
            }
        }
    }

    /// The item a copy's status rests on. A verified mirror's is its core's item as this node sees it, once that item
    /// records this node; until then its own older item, if any. Every other copy's is its own item, as always, or,
    /// when it has none, an item that records this node's copy (written while it was a verified mirror; the helper
    /// checks each recorded key check against the stored key over this node's vault id): that is how a mirror
    /// restores when its core is gone or no longer paired.
    static func items(for link: PlacementLink, backupNodeID: String, vaultUUID: String, in items: [BackupItem])
        -> (item: BackupItem?, canonical: BackupItem?, older: [BackupItem])
    {
        let own = items.filter { $0.nodeID == backupNodeID && $0.vaultUUID == vaultUUID }
        guard let core = link.core else {
            if let item = own.first { return (item, nil, []) }
            let recorded = items.first { $0.placement(nodeID: backupNodeID, vaultUUID: vaultUUID) != nil }
            return (recorded?.view(nodeID: backupNodeID, vaultUUID: vaultUUID), recorded, [])
        }
        let canonical = items.first { $0.nodeID == core.backupNodeID && $0.vaultUUID == String(core.key.vaultID) }
        let older = own.filter(\.placements.isEmpty)
        let view = canonical?.view(nodeID: backupNodeID, vaultUUID: vaultUUID)
        return (view ?? older.first, canonical, older)
    }

    /// A vault's status from the node's record alone: `exported_version` moves only when Desktop confirmed a backup
    /// 1Password had read back (or the CLI exported), so it is a sound stand-in until 1Password is read. Never
    /// `backedUp(confirmed: false)` (that needs the item).
    public static func recordStatus(_ daemon: DaemonKeyStatus) -> BackupStatus {
        if !daemon.keyAvailable {
            return .keyUnavailable(.init(
                reason: daemon.unavailableReason ?? "key_unavailable", detail: daemon.unavailableDetail,
                versions: daemon.unreadableVersions, backup: .notChecked))
        }
        let exported = daemon.exportedVersion == daemon.version
        if daemon.rotationInProgress {
            return .rotating(missingVersions: exported ? [] : [daemon.version])
        }
        if exported { return .backedUp(confirmed: true) }
        return daemon.exportedVersion == nil ? .needsBackup(.neverBackedUp) : .needsBackup(.newVersion(daemon.version))
    }
}
