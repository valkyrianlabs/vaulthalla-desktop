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
    /// For a verified mirror: items that back up this node's copy on their own (one item per node: what earlier versions
    /// wrote, and where this node's keys go while its core's item lacks some of them). Never archived or removed by
    /// Desktop; recorded in the core's item by a backup once that item holds every version of one.
    public let olderItems: [BackupItem]
    /// Every item this node's copy can restore from, each as this node sees it: `item` first, then any other item that
    /// records this node's copy and agrees with the node (each check verified by the helper over this node's vault id).
    /// Empty when 1Password wasn't read.
    public let recoverySources: [RecoverySource]

    public init(
        nodeID: NodeID, nodeName: String, backupNodeID: String, vaultID: Int64, vaultName: String, deleted: Bool,
        daemon: DaemonKeyStatus, item: BackupItem?, status: BackupStatus, onePasswordChecked: Bool,
        lastSalvage: WsModel.VaultKeySalvageReport? = nil, link: PlacementLink = .alone,
        canonicalItem: BackupItem? = nil, olderItems: [BackupItem] = [], recoverySources: [RecoverySource] = []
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
        self.recoverySources = recoverySources
    }

    /// The same row with what 1Password holds now (after a reconcile, for example).
    public func with(items: [BackupItem]) -> VaultKeyRow {
        let found = VaultKeyRows.items(for: link, backupNodeID: backupNodeID, vaultUUID: daemon.vaultUUID, daemon: daemon,
                                       in: items)
        return VaultKeyRow(
            nodeID: nodeID, nodeName: nodeName, backupNodeID: backupNodeID, vaultID: vaultID, vaultName: vaultName,
            deleted: deleted, daemon: daemon, item: found.item,
            status: BackupStatus.evaluate(daemon: daemon, item: found.item), onePasswordChecked: true,
            lastSalvage: lastSalvage, link: link, canonicalItem: found.canonical, olderItems: found.older,
            recoverySources: found.sources)
    }

    // MARK: One item per vault

    /// This node's copy as another node's item records it, for the helper's per-placement reveal: non-nil only when
    /// `item` is such an item seen as this node (a placement it records), never for this node's own item.
    public var placementRef: PlacementRef? {
        guard let item else { return nil }
        if let source = recoverySources.first(where: { $0.view.itemID == item.itemID }) { return placementRef(for: source) }
        guard let canonicalItem, item.itemID == canonicalItem.itemID,
              canonicalItem.placement(nodeID: backupNodeID, vaultUUID: String(vaultID)) != nil else { return nil }
        return PlacementRef(nodeID: backupNodeID, nodeName: nodeName, vaultUUID: String(vaultID), vaultName: vaultName)
    }

    /// The placement to name when revealing from `source`: nil for this node's own item.
    public func placementRef(for source: RecoverySource) -> PlacementRef? {
        guard source.isPlacement else { return nil }
        return PlacementRef(nodeID: backupNodeID, nodeName: nodeName, vaultUUID: String(vaultID), vaultName: vaultName)
    }

    /// Whether the core's item covers an older item of this node: every version the older item holds is recorded for
    /// this node in the core's item under the same key check (each verified by the helper against the stored key over
    /// this node's vault id, in both items, neither of which looks damaged). Only then may the person be told they can
    /// archive it.
    public func coverage(of older: BackupItem) -> OlderItemCoverage {
        guard older.issues.isEmpty else { return .damaged(older.issues) }
        guard let canonicalItem, canonicalItem.issues.isEmpty else { return .notRecorded }
        // Versions only the older item holds: the core's item never takes a version from it, so it is a separate
        // backup until the core's own backups hold them.
        let held = Set(canonicalItem.versions.map(\.version))
        let lacking = older.versions.map(\.version).filter { !held.contains($0) }.sorted(by: >)
        if !lacking.isEmpty {
            return lacking.count == older.versions.count ? .separate(versions: lacking) : .missing(versions: lacking)
        }
        guard let recorded = canonicalItem.placement(nodeID: backupNodeID, vaultUUID: String(vaultID)),
              recorded.issues.isEmpty else { return .notRecorded }
        let unrecorded = older.versions.filter { version in
            recorded.versions.first { $0.version == version.version }?.keyCheck != version.keyCheck
        }.map(\.version)
        return unrecorded.isEmpty ? .covered(by: canonicalItem) : .notRecorded
    }

    /// Older items a backup records in the core's item now: not covered yet, and the core's item holds every version
    /// of each (the helper still compares the bytes). Older items with versions the core's item lacks, or that look
    /// damaged, are left as they are: separate backups, which no backup needs to touch.
    public var reconcilableOlderItems: [BackupItem] {
        guard let canonicalItem, canonicalItem.issues.isEmpty else { return [] }
        return olderItems.filter { coverage(of: $0) == .notRecorded }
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
        let held = required.compactMap { restoreSource(for: $0) }
        guard !held.isEmpty else { return nil }
        let unattested = required.filter { version in
            guard let stored = restoreSource(for: version)?.view.version(version) else { return true }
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

    /// The versions a restore sends: those the node needs (or reports missing) that any item recording this node's
    /// copy holds (``recoverySources``), newest first.
    public var restoreVersions: [Int] {
        let wanted = Set(daemon.requiredVersions + daemon.missingVersions)
        return restorePlan(wanted).flatMap(\.versions).sorted(by: >)
    }

    /// The items a restore reads, in order: `item`, then the other ``recoverySources``.
    var restoreSources: [RecoverySource] {
        if !recoverySources.isEmpty { return recoverySources }
        return item.map { [RecoverySource(view: $0, isPlacement: placementRef != nil)] } ?? []
    }

    /// The item a restore reads `version` from: the first of ``restoreSources`` that holds it.
    public func restoreSource(for version: Int) -> RecoverySource? {
        restoreSources.first { $0.view.version(version) != nil }
    }

    /// Which versions a restore reads from which item: each version of `wanted` (every version any of them holds when
    /// nil) from the first item holding it, newest first. Items that give nothing are left out.
    public func restorePlan(_ wanted: Set<Int>?) -> [(source: RecoverySource, versions: [Int])] {
        var taken: Set<Int> = []
        return restoreSources.compactMap { source in
            let versions = source.view.versions.map(\.version)
                .filter { (wanted?.contains($0) ?? true) && !taken.contains($0) }.sorted(by: >)
            taken.formUnion(versions)
            return versions.isEmpty ? nil : (source, versions)
        }
    }

    /// Where a restore takes each version's attestation from, newest first.
    public var attestationSources: [(version: Int, source: AttestationSource)] {
        restoreVersions.map { version in
            (version, importAttestation(version, stored: restoreSource(for: version)?.view.version(version)?.attestation).source)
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
        status.wantsSync || !attestationsToStore.isEmpty || (canonicalItem != nil && !reconcilableOlderItems.isEmpty)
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
    /// The core's item lacks these versions of it (newest first) and holds the others: keep it. The core's item never
    /// takes a version from it; it is covered once the core's own backups hold them.
    case missing(versions: [Int])
    /// The core's item holds none of its versions (these, newest first): a separate older backup. Keep it.
    case separate(versions: [Int])
    /// The core's item holds every version of it but doesn't record this node for them yet (or there is no core's
    /// item): a backup records it. Keep it until then.
    case notRecorded
    /// The older item itself looks damaged, so nothing can be shown about it: keep it and check it in 1Password.
    case damaged([String])
}

/// One item a node's copy can restore from, as that node sees it (``BackupItem/view(nodeID:vaultUUID:)``).
public struct RecoverySource: Sendable, Equatable {
    public let view: BackupItem
    /// The item records this node's copy as a placement (another node's item); false for the node's own item.
    public let isPlacement: Bool

    public init(view: BackupItem, isPlacement: Bool) {
        self.view = view
        self.isPlacement = isPlacement
    }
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
                    Self.items(for: link, backupNodeID: node.backupID, vaultUUID: daemon.vaultUUID, daemon: daemon, in: $0)
                }
                let evaluated = items == nil ? recordStatus(daemon) : BackupStatus.evaluate(daemon: daemon, item: found?.item)
                return VaultKeyRow(
                    nodeID: node.id, nodeName: node.name, backupNodeID: node.backupID, vaultID: status.vaultID,
                    vaultName: status.vaultName, deleted: status.deleted, daemon: daemon, item: found?.item,
                    status: evaluated, onePasswordChecked: items != nil, lastSalvage: status.lastSalvage, link: link,
                    canonicalItem: found?.canonical, olderItems: found?.older ?? [],
                    recoverySources: found?.sources ?? [])
            }
        }
    }

    /// The item a copy's status rests on, and every item it can restore from. Candidates are every item that backs up
    /// this node's copy: its own items, and items that record it as a placement (written while it was a verified mirror;
    /// the helper checks each recorded key check against the stored key over this node's vault id). The one whose
    /// status counts is the freshest that agrees with the node: holds the node's current version, then the most of
    /// the versions it needs, then the newest current version. Ties go to the vault's one item for a verified mirror
    /// (its core's, once it records this node), and to the copy's own item otherwise. Nothing is preferred for what it
    /// is when it is staler: a mirror ahead of its core reads its own item, and a mirror whose core is no longer paired
    /// reads the core's item that records it with newer versions than its own older item. A preferred candidate the
    /// node disagrees with (a version under another key check) or that looks damaged is chosen over the others, so a
    /// real mismatch still shows. With nothing that agrees, the preferred candidate.
    static func items(for link: PlacementLink, backupNodeID: String, vaultUUID: String, daemon: DaemonKeyStatus?,
                      in items: [BackupItem])
        -> (item: BackupItem?, canonical: BackupItem?, older: [BackupItem], sources: [RecoverySource])
    {
        let own = items.filter { $0.nodeID == backupNodeID && $0.vaultUUID == vaultUUID }
        let canonical = link.core.flatMap { core in
            items.first { $0.nodeID == core.backupNodeID && $0.vaultUUID == String(core.key.vaultID) }
        }
        // In order of preference, the preferred kind first.
        var candidates: [(source: RecoverySource, preferred: Bool)] = []
        func add(_ view: BackupItem?, placement: Bool, preferred: Bool) {
            guard let view, !candidates.contains(where: { $0.source.view.itemID == view.itemID }) else { return }
            candidates.append((RecoverySource(view: view, isPlacement: placement), preferred))
        }
        if let canonical { add(canonical.view(nodeID: backupNodeID, vaultUUID: vaultUUID), placement: true, preferred: true) }
        for item in own { add(item, placement: false, preferred: canonical == nil) }
        for item in items where item.placement(nodeID: backupNodeID, vaultUUID: vaultUUID) != nil {
            add(item.view(nodeID: backupNodeID, vaultUUID: vaultUUID), placement: true, preferred: false)
        }

        let usable = candidates.filter { candidate in
            daemon.map { Self.agrees(candidate.source.view, with: $0) } ?? candidate.source.view.issues.isEmpty
        }
        let chosen: RecoverySource? = {
            guard let daemon else { return usable.first?.source ?? candidates.first?.source }
            if let conflicting = candidates.first(where: {
                $0.preferred && (Self.disagrees($0.source.view, with: daemon) || !$0.source.view.issues.isEmpty)
            }) {
                return conflicting.source
            }
            var best: (source: RecoverySource, score: [Int])?
            for candidate in usable {
                let score = Self.freshness(candidate.source.view, for: daemon)
                if best.map({ score.lexicographicallyPrecedes($0.score) || score == $0.score }) ?? false { continue }
                best = (candidate.source, score)
            }
            return best?.source ?? candidates.first?.source
        }()
        let sources = chosen.map { chosen in [chosen] + usable.map(\.source).filter { $0.view.itemID != chosen.view.itemID } }
            ?? []
        let older = link.core == nil ? [] : own.filter(\.placements.isEmpty)
        // For any other copy, the item behind a chosen placement view (it records this node's copy).
        let recording = link.core == nil && chosen?.isPlacement == true
            ? items.first { $0.itemID == chosen?.view.itemID } : nil
        return (chosen?.view, canonical ?? recording, older, sources)
    }

    /// The node needs and has a key check for a version the item holds under another check, or the item says the node
    /// is on another key as current: a real disagreement.
    static func disagrees(_ item: BackupItem, with daemon: DaemonKeyStatus) -> Bool {
        var known = daemon.neededKeyChecks
        if let check = daemon.keyCheck { known[daemon.version] = check }
        if item.currentVersion == daemon.version, let check = daemon.keyCheck, item.keyCheck != check { return true }
        return item.versions.contains { stored in known[stored.version].map { $0 != stored.keyCheck } ?? false }
    }

    /// An item the node can restore from and back up against: for this vault, not damaged, not ahead of the node, and
    /// holding no version under another key check than the node's.
    static func agrees(_ item: BackupItem, with daemon: DaemonKeyStatus) -> Bool {
        item.vaultUUID == daemon.vaultUUID && item.issues.isEmpty && item.currentVersion <= daemon.version
            && !disagrees(item, with: daemon)
    }

    /// How fresh an item is for the node, compared lexicographically: holds its current version, how many of the
    /// versions it needs, its own current version.
    static func freshness(_ item: BackupItem, for daemon: DaemonKeyStatus) -> [Int] {
        let held = Set(item.versions.map(\.version))
        return [held.contains(daemon.version) ? 1 : 0, daemon.requiredVersions.filter(held.contains).count,
                item.currentVersion]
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
