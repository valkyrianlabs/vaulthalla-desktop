import Foundation
import VHContract
import VHCore
public import VHNodes
public import VHOnePassword
public import VHTransport

/// What happened to one vault in a sync.
public enum VaultSyncOutcome: Sendable, Equatable {
    /// 1Password holds every version the vault needs, read back, and the node recorded the backup. `written` is false
    /// when 1Password already held exactly this (only the node's record moved, or nothing at all).
    case backedUp(version: Int, written: Bool)
    /// 1Password stored the keys, but the node refused the confirmation: it rotated in between (`conflict`). The
    /// backup isn't recorded; the next sync stores the new key too.
    case storedNotConfirmed(version: Int, reason: String)
    /// The keys were already in 1Password; the node's attestations of these versions were added to the item (metadata
    /// only, no key moved), so the backup restores on its own.
    case attestationsStored(versions: [Int])
    /// Left alone, and why: already backed up, or a state a sync never writes over (a mismatch, an unreadable key,
    /// an offline node).
    case skipped(String)
    case failed(step: VaultSyncStep, message: String)

    public var succeeded: Bool {
        switch self {
        case .backedUp, .attestationsStored: true
        default: false
        }
    }

    /// 1Password's key versions may have changed: the run stored keys.
    var wroteKeys: Bool {
        switch self {
        case .backedUp(_, let written): written
        case .storedNotConfirmed: true
        default: false
        }
    }
}

public enum VaultSyncStep: String, Sendable, Equatable {
    /// Getting this Mac's key-backup grant to cover the vault (`device.backup.grant.*`, one approval on this Mac).
    case approve
    /// Reading the keys from the node (`vault.keys.export`).
    case export
    /// Writing them to 1Password (`item.upsert`).
    case store
    /// Recording the backup on the node (`vault.keys.export.confirm`).
    case confirm
    /// Recording a mirror's older per-node item in its core's item (`item.reconcile`), before anything else. Fails only
    /// when the two items disagree about a key.
    case reconcile
}

/// Progress of a sync, vault by vault.
public enum VaultSyncEvent: Sendable {
    /// The run is about to ask for one approval on this Mac so that `vaults` vaults on the node back up without asking.
    case approving(nodeName: String, vaults: Int)
    case started(rowID: String)
    case finished(rowID: String, VaultSyncOutcome)
}

/// This Mac's approval keys as a backup run uses them (the app's `ApprovalKeys`): the key for a node, and setting one
/// up inline when there is none. Keys never leave the signer.
public struct KeyBackupApprovals: Sendable {
    public enum Key: Sendable {
        case ready(signer: any ApprovalSigner, context: ApprovalContext)
        /// This Mac has no approval key for the node.
        case none
        /// This Mac can't answer the node's approvals, in plain words (it knows too little about the node, or another
        /// Vaulthalla process manages this Mac's keys).
        case unavailable(String)
    }

    public var key: @Sendable (KeyBackupNode) async -> Key
    /// Registers a first approval key on the node without waiting for a console approval
    /// (``ApprovalKeySetup/register(_:via:slot:waitForConsole:every:sleep:waitingForConsole:isolation:)`` with
    /// `waitForConsole` false), stored only once the node took it.
    public var register: @Sendable (KeyBackupNode) async -> ApprovalKeySetup.Outcome

    public init(key: @escaping @Sendable (KeyBackupNode) async -> Key,
                register: @escaping @Sendable (KeyBackupNode) async -> ApprovalKeySetup.Outcome) {
        self.key = key
        self.register = register
    }
}

/// Where a run stands with one node's key-backup grant before it exports anything there.
public enum NodeCoverage: Sendable, Equatable {
    /// Exports go ahead. `grants` is false on a node whose Vaulthalla predates grants (an export may still ask for an
    /// approval there, reported per vault).
    case ready(grants: Bool)
    /// No export goes ahead on the node; each vault that would export fails with this sentence. Vaults that need no
    /// export (only the node's record, or attestations) still sync.
    case blocked(String)
    /// The person cancelled the prompt: the node's vaults end "Cancelled" and nothing more is sent to it.
    case cancelled
}

/// Backs vault keys up to 1Password (architecture §6): for each vault that isn't backed up, `vault.keys.export` over
/// the node's Device session, every needed version handed to `item.upsert` as `SecretBytes`, the export released
/// right after, then `vault.keys.export.confirm {vault_id, version, key_check}` with what 1Password read back. A
/// vault that 1Password already holds only gets the confirmation, without moving any key, and the node's attestations
/// 1Password lacks (`item.attest`, metadata only). Vaults are done one at a time; a failure stops only its own vault.
///
/// The node exports without a prompt only the vaults this Mac's key-backup grant names. With `approvals`, before a
/// node's first export the run reads the grant and, when vaults it is about to export aren't covered, makes one
/// request covering them all (``KeyBackupGrantRequest``), answered by this Mac's approval key: one Touch ID, Apple
/// Watch or password prompt per node, none when nothing new needs covering. A Mac without an approval key there sets
/// one up first when the node takes it without its web console.
public struct KeyBackupSync: Sendable {
    public let store: any KeyBackupStore
    public let settings: OnePasswordSettings
    public let approvals: KeyBackupApprovals?

    public init(store: any KeyBackupStore, settings: OnePasswordSettings, approvals: KeyBackupApprovals? = nil) {
        self.store = store
        self.settings = settings
        self.approvals = approvals
    }

    /// Connects to the account and finds (or creates) the vault. Throws `OnePasswordHelperError` with the helper's
    /// hint for the user (integration off, locked, declined).
    public func prepare() async throws -> OnePasswordVault {
        _ = try await store.checkAccount(settings.account)
        return try await store.ensureVault(title: settings.vaultTitle)
    }

    /// Every item's metadata in the backup vault.
    public func items(in vault: OnePasswordVault) async throws -> [BackupItem] {
        try await store.listItems(onePasswordVaultID: vault.id)
    }

    /// Syncs `rows` (on `nodes`) into `vault`. Rows that don't want a sync come back skipped with the reason.
    /// `force` backs up vaults that are already backed up again ("Back up again": the node records an attestation of
    /// each version as it exports it, and the item stores them).
    ///
    /// A vault's core is backed up before its verified mirrors (otherwise in the order given): only the core's own
    /// backup puts keys in its item, and a mirror is recorded there only for keys it already holds, so this order ends
    /// the usual run with one item. A mirror whose core this run wrote to 1Password is synced against 1Password as it
    /// is then.
    public func run(
        _ rows: [VaultKeyRow], nodes: [KeyBackupNode], into vault: OnePasswordVault, force: Bool = false,
        progress: @Sendable (VaultSyncEvent) async -> Void = { _ in }
    ) async -> [String: VaultSyncOutcome] {
        var outcomes: [String: VaultSyncOutcome] = [:]
        var coverage: [NodeID: NodeCoverage] = [:]
        for var row in Self.coresFirst(rows) {
            if Task.isCancelled { break }
            if let core = row.link.core, outcomes["\(core.key.nodeID.rawValue)/\(core.key.vaultID)"]?.wroteKeys == true,
               let items = try? await store.listItems(onePasswordVaultID: vault.id) {
                row = row.with(items: items)
            }
            let node = nodes.first(where: { $0.id == row.nodeID })
            // Once per node, before anything is exported there: the vaults of this run it will export, covered.
            if let node, let approvals, coverage[node.id] == nil {
                let vaults = rows.filter { $0.nodeID == node.id && Self.exports($0, force: force) }.map(\.vaultID)
                coverage[node.id] = await cover(vaults, on: node, approvals: approvals) { count in
                    await progress(.approving(nodeName: node.name, vaults: count))
                }
            }
            await progress(.started(rowID: row.id))
            let outcome: VaultSyncOutcome
            if let node {
                switch coverage[node.id] ?? .ready(grants: true) {
                case .cancelled:
                    outcome = .skipped(KeyBackupWords.cancelled)
                case .blocked(let words) where Self.exports(row, force: force):
                    outcome = .failed(step: .approve, message: words)
                case .ready(let grants):
                    outcome = await backUp(row, on: node, into: vault, force: force, grants: grants)
                case .blocked:
                    outcome = await backUp(row, on: node, into: vault, force: force)
                }
            } else {
                outcome = .skipped("The node isn't connected.")
            }
            outcomes[row.id] = outcome
            await progress(.finished(rowID: row.id, outcome))
        }
        return outcomes
    }

    /// `rows` with every vault's core before its verified mirrors, otherwise in the order given.
    static func coresFirst(_ rows: [VaultKeyRow]) -> [VaultKeyRow] {
        let cores = Set(rows.compactMap(\.link.core?.key))
        return rows.enumerated().sorted { a, b in
            let ka = PlacementKey(nodeID: a.element.nodeID, vaultID: a.element.vaultID)
            let kb = PlacementKey(nodeID: b.element.nodeID, vaultID: b.element.vaultID)
            let ra = cores.contains(ka) ? 0 : a.element.link.core == nil ? 1 : 2
            let rb = cores.contains(kb) ? 0 : b.element.link.core == nil ? 1 : 2
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// Makes this Mac's grant on `node` cover `vaultIDs` (the vaults this run exports there): reads it, and when it
    /// doesn't cover them all asks once (`asking` is told first, with how many vaults are new), setting up this Mac's
    /// approval key first when it has none there and the node takes one without its web console.
    public func cover(_ vaultIDs: [Int64], on node: KeyBackupNode, approvals: KeyBackupApprovals,
                      asking: (Int) async -> Void = { _ in }) async -> NodeCoverage {
        guard !vaultIDs.isEmpty else { return .ready(grants: true) }
        if await node.transport.commandSupport(.deviceBackupGrantList) == .no { return .ready(grants: false) }
        let grants = KeyBackupGrantCommands(node.transport)
        let current: KeyBackupGrant?
        do {
            current = KeyBackupGrant.current(in: try await grants.list())
        } catch {
            if error.isUnknownCommand { return .ready(grants: false) }
            return .blocked(KeyBackupGrantCopy.refused(error, node: node.name))
        }
        let requests = KeyBackupGrantRequest.covering(vaultIDs, grant: current)
        guard !requests.isEmpty else { return .ready(grants: true) }
        let covered = Set(current.flatMap { $0.isLive ? $0.vaultIDs : nil } ?? [])
        let new = Set(vaultIDs).subtracting(covered).count
        // A paused grant naming them all is resumed for every vault of the run.
        await asking(new > 0 ? new : Set(vaultIDs).count)

        var registered = false
        while true {
            switch await approvals.key(node) {
            case .unavailable(let words):
                return .blocked(words)
            case .none:
                if let blocked = await register(on: node, approvals: approvals, after: registered) { return blocked }
                registered = true
            case .ready(let signer, let context):
                switch await grants.approve(requests, signer: signer, context: context, node: node.name) {
                case .approved: return .ready(grants: true)
                case .cancelled: return .cancelled
                case .failed(let words): return .blocked(words)
                case .needsApprovalKey:
                    // The node doesn't know the key this Mac holds for it (it was reset, or never took it).
                    if let blocked = await register(on: node, approvals: approvals, after: registered) { return blocked }
                    registered = true
                }
            }
        }
    }

    /// Sets up this Mac's approval key on the node inline; nil once the node took it. Never twice in one run.
    private func register(on node: KeyBackupNode, approvals: KeyBackupApprovals, after registered: Bool) async
        -> NodeCoverage?
    {
        guard !registered else { return .blocked(KeyBackupGrantCopy.approvalKeyNeeded(node: node.name)) }
        switch await approvals.register(node) {
        case .registered: return nil
        case .consoleApprovalNeeded: return .blocked(KeyBackupGrantCopy.approvalKeyNeeded(node: node.name))
        case .refused(let words): return .blocked("\(node.name) didn’t take this Mac’s approval key: \(words)")
        case .notApproved(let state): return .blocked(KeyBackupGrantCopy.notApproved(state, node: node.name))
        }
    }

    /// What a sync does for one vault, decided before anything is sent.
    enum Plan: Equatable {
        /// Export the keys and store them (`vault.keys.export`, the step a grant must cover).
        case export
        /// 1Password holds it and the checks agree: only the node's record is behind. No key moves.
        case record(BackupItem)
        /// Store the node's attestations 1Password lacks, if any; otherwise skipped with this reason.
        case attest(otherwise: String)
        case skip(String)
    }

    static func plan(_ row: VaultKeyRow, force: Bool) -> Plan {
        switch row.status {
        case .backedUp where force:
            .export
        case .backedUp(confirmed: true):
            .attest(otherwise: "Already backed up.")
        case .backedUp(confirmed: false):
            row.item.map(Plan.record) ?? .export
        case .mismatch:
            .skip("1Password and \(row.nodeName) disagree about this key. Check the item before syncing.")
        case .keyUnavailable:
            // Versions the node still reads may carry attestations 1Password lacks; no key moves for those either.
            .attest(otherwise: "\(row.nodeName) can't read this vault's key. Restore it from 1Password instead.")
        case .unknown:
            .skip("\(row.nodeName) isn't connected.")
        case .rotating(let missing) where missing.isEmpty && !force:
            .attest(otherwise: "A key rotation is under way; 1Password already holds every key it needs.")
        case .needsBackup, .rotating:
            // The export carries the node's attestations; the upsert stores them with the keys.
            .export
        }
    }

    /// Whether syncing `row` exports its keys from the node.
    public static func exports(_ row: VaultKeyRow, force: Bool) -> Bool {
        plan(row, force: force) == .export
    }

    /// One vault. `grants` is false on a node whose Vaulthalla predates key-backup grants (only the words for an
    /// export that asks for an approval differ).
    public func backUp(
        _ row: VaultKeyRow, on node: KeyBackupNode, into vault: OnePasswordVault, force: Bool = false,
        grants: Bool = true
    ) async -> VaultSyncOutcome {
        let keys = VaultKeyCommands(node.transport)
        var row = row
        // A mirror's older per-node items whose every version its core's item holds are recorded there first (the
        // helper compares the key bytes; the older items stay as they are). Only a disagreement about a key stops this
        // vault: nothing is exported or written over it. An older item with versions the core's item lacks, or one that
        // shares none with it, is a separate backup and isn't sent at all; any other failure here leaves the older item
        // unrecorded and the backup goes on.
        if let canonical = row.canonicalItem, row.link.core != nil, !row.reconcilableOlderItems.isEmpty {
            for older in row.reconcilableOlderItems {
                do {
                    _ = try await store.reconcile(ReconcileRequest(
                        onePasswordVaultID: vault.id, itemID: canonical.itemID, fromItemID: older.itemID))
                } catch let error as OnePasswordHelperError where error.code == .versionConflict {
                    return .failed(step: .reconcile, message: KeyBackupWords.reconcile(error, row: row))
                } catch {
                    continue
                }
            }
            do {
                row = row.with(items: try await store.listItems(onePasswordVaultID: vault.id))
            } catch {
                return .failed(step: .store, message: KeyBackupWords.onePassword(error))
            }
        }
        switch Self.plan(row, force: force) {
        case .export:
            break
        case .record(let item):
            if case .failed(let step, let message)? = await storeAttestations(row, into: vault) {
                return .failed(step: step, message: message)
            }
            return await confirm(keys, vaultID: row.vaultID, version: item.currentVersion, keyCheck: item.keyCheck,
                                 written: false)
        case .attest(let otherwise):
            return await storeAttestations(row, into: vault) ?? .skipped(otherwise)
        case .skip(let reason):
            return .skipped(reason)
        }

        let stored: BackupUpsertOutcome
        let exportedVersion: Int
        do {
            // The export lives only in this scope: its SecretBytes are released (and zeroed) once the upsert returns.
            let exported: ExportedVaultKeys
            // A node that negotiated without the command isn't asked; a legacy one is, and its refusal read as before.
            if await node.transport.commandSupport(.vaultKeysExport) == .no {
                return .failed(step: .export, message: KeyBackupWords.exportUnsupported(node: row.nodeName))
            }
            do {
                exported = try await keys.export(vaultID: row.vaultID)
            } catch {
                return .failed(step: .export, message: KeyBackupWords.export(error, node: row.nodeName, grants: grants))
            }
            guard exported.vaultID == row.vaultID, !exported.versions.isEmpty else {
                return .failed(step: .export, message: "\(row.nodeName) answered with another vault's keys.")
            }
            exportedVersion = exported.currentVersion
            stored = try await store.upsert(BackupUpsert(
                onePasswordVaultID: vault.id, nodeID: row.backupNodeID, nodeName: row.nodeName,
                vaultUUID: String(row.vaultID), vaultName: exported.vaultName, currentVersion: exported.currentVersion,
                versions: exported.versions.map {
                    KeyVersion(version: $0.version, key: $0.key, keyCheck: $0.keyCheck, needed: true,
                               attestation: $0.attestation)
                },
                // A verified mirror is recorded in its core's item when that item holds every key it exported (the
                // helper checks; otherwise they go to its own item). Only if the export is what the link was verified
                // for: the node may have rotated or recovered a key since its status was read (a Touch ID prompt can
                // sit in between), and then this copy stands alone for this run.
                canonical: Self.exportMatchesLineage(exported, row.daemon) ? row.link.core?.ref : nil))
        } catch {
            return .failed(step: .store, message: KeyBackupWords.onePassword(error))
        }
        guard stored.currentVersion == exportedVersion else {
            return .failed(step: .store, message: "1Password's copy doesn't hold the version \(row.nodeName) exported.")
        }
        // Confirm with what 1Password read back, never with what was sent.
        return await confirm(keys, vaultID: row.vaultID, version: stored.currentVersion, keyCheck: stored.keyCheck,
                             written: stored.written)
    }

    /// Whether `exported` holds exactly the keys the row's link was verified for: the current version the node's status
    /// named, and only versions the status listed (each one's origin was checked), each under the key check the status
    /// gave for it.
    static func exportMatchesLineage(_ exported: ExportedVaultKeys, _ daemon: DaemonKeyStatus) -> Bool {
        var checks = daemon.neededKeyChecks
        if let check = daemon.keyCheck { checks[daemon.version] = check }
        return exported.currentVersion == daemon.version
            && exported.versions.allSatisfy { checks[$0.version] != nil && checks[$0.version] == $0.keyCheck }
    }

    /// The node's attestations 1Password lacks for keys it already holds (``VaultKeyRow/attestationsToStore``), added
    /// to the item without moving a key. nil when there are none (or 1Password already had its own).
    private func storeAttestations(_ row: VaultKeyRow, into vault: OnePasswordVault) async -> VaultSyncOutcome? {
        guard let update = row.attestationUpdate(versions: row.attestationsToStore, in: vault) else { return nil }
        do {
            let outcome = try await store.attest(update)
            return outcome.stored.isEmpty ? nil : .attestationsStored(versions: outcome.stored)
        } catch {
            return .failed(step: .store, message: KeyBackupWords.onePassword(error))
        }
    }

    private func confirm(_ keys: VaultKeyCommands, vaultID: Int64, version: Int, keyCheck: String, written: Bool) async
        -> VaultSyncOutcome
    {
        do {
            _ = try await keys.confirm(vaultID: vaultID, version: version, keyCheck: keyCheck)
            return .backedUp(version: version, written: written)
        } catch .conflict(let message) {
            return .storedNotConfirmed(version: version, reason: message)
        } catch {
            return .failed(step: .confirm, message: KeyBackupWords.node(error))
        }
    }
}

/// Plain words for what went wrong, in the daemon's or the helper's terms where they have them.
public enum KeyBackupWords {
    /// A node's vaults after the person cancelled the approval prompt.
    public static let cancelled = "Cancelled."

    /// `grants` is false on a node whose Vaulthalla predates key-backup grants.
    public static func export(_ error: WsError, node: String, grants: Bool = true) -> String {
        switch error {
        case .denied:
            "This account may not export vault keys on \(node) (it needs the encryption-key Export permission)."
        case .refused("export_requires_device", let message), .needsConfirmation("export_requires_device", let message):
            message
        case .stepUpRequired:
            // Never answered here: one approval covers the whole run, not each export.
            grants
                ? "\(node) asked for an approval for this vault’s key, so it wasn’t backed up: this Mac’s key backup there doesn’t cover it yet. Back up again to cover it."
                : "\(node)’s Vaulthalla asks for an approval for every key it exports. Update Vaulthalla on \(node) to back up with one approval on this Mac."
        default:
            unsupported(error) ? exportUnsupported(node: node) : self.node(error)
        }
    }

    /// An older item of a mirror that couldn't be recorded in its core's item because the two disagree about a key.
    public static func reconcile(_ error: any Error, row: VaultKeyRow) -> String {
        let core = row.link.core?.nodeName ?? "its core"
        if (error as? OnePasswordHelperError)?.code == .versionConflict {
            return "1Password’s older item for \(row.vaultName) on \(row.nodeName) doesn’t hold the same keys as the item for \(core), so neither was changed. Check both items in 1Password."
        }
        return onePassword(error)
    }

    /// The node's Vaulthalla has no `vault.keys.export`.
    public static func exportUnsupported(node: String) -> String {
        "\(node) runs a Vaulthalla without key backup (vault.keys.export). Update it first."
    }

    public static func node(_ error: WsError) -> String {
        switch error {
        case .disconnected: "Not connected to the node."
        case .timeout: "The node hasn't answered yet; it may still be working on it."
        case .denied(let message): "Not allowed: \(message)"
        default: unsupported(error) ? "The node runs a Vaulthalla without key backup. Update it first." : error.message
        }
    }

    public static func onePassword(_ error: any Error) -> String {
        guard let error = error as? OnePasswordHelperError else { return "1Password: \(error.localizedDescription)" }
        switch error {
        case .refused(let code, let message, let hint, _):
            if code == .keyCheckMismatch {
                return "The node's key doesn't match its key check, so it wasn't stored. Nothing was written."
            }
            return hint.map { "\(message.capitalizedSentence). \($0)" } ?? message.capitalizedSentence + "."
        case .timeout: return "1Password didn't answer in time (an approval prompt may be waiting)."
        case .launchFailed: return "The 1Password helper couldn't start. Reinstall Vaulthalla."
        default: return error.description
        }
    }

    /// A daemon that doesn't know the command at all: the typed `unknown_command`, or a legacy daemon's words for it
    /// (`WsError.isUnknownCommand`). Callers that know the node ask `supports(command:)` before sending.
    public static func unsupported(_ error: WsError) -> Bool {
        error.isUnknownCommand
    }
}

extension String {
    var capitalizedSentence: String { prefix(1).uppercased() + dropFirst() }
}
