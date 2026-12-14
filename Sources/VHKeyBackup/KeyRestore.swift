public import Foundation
public import VHContract
public import VHCore
public import VHNodes
public import VHOnePassword
import VHTransport
import Darwin

/// Restoring a vault's keys from its 1Password backup (decision D7), in three steps:
///
/// 1. ``verify(daemon:item:)``: compare what 1Password stores (versions and key checks, metadata only) with what the
///    node reports. Nothing leaves 1Password.
/// 2. ``exportDocument(_:in:exportedBy:)``: reveal every stored version into the `vh vault keys export` JSON, for a
///    file the user picks (``SecretFile/write(_:to:)``, mode 0600).
/// 3. ``importToNode(_:on:in:mode:confirmName:exportedBy:)``: reveal the versions the node needs and send them, with
///    the attestations 1Password stored, with `vault.keys.import` over the paired connection. In `recover` mode the
///    daemon restores only versions its own attestation proves are the vault's (never a key of the caller's own) and
///    asks for the vault's name before writing (`vault_key_import`); the rest come back `needs_salvage`, untouched.
///    `salvage` is the separate, explicit step for those (`vault_key_salvage`). Only the daemon's answer says the
///    vault is recovered. A version 1Password holds without an attestation gets the node's own record of it, from
///    `vault.keys.status` (backups made before the node recorded attestations need no redoing).
/// 4. ``storeAttestations(restoredBy:row:in:)``: after a recover, the attestations the node proved go into the item.
///
/// Revealed keys live only for the duration of one call.
public struct KeyRestore: Sendable {
    public let store: any KeyBackupStore

    public init(store: any KeyBackupStore) {
        self.store = store
    }

    // MARK: 1. Verify

    public struct Verification: Sendable, Equatable {
        public enum Verdict: Sendable, Equatable {
            /// 1Password's key check equals the node's.
            case matches
            /// They differ: this backup holds another key under that version.
            case differs
            /// The node needs the version but can't read it; 1Password holds it (restorable).
            case restorable
            /// The node needs it; 1Password doesn't hold it.
            case missingFromBackup
            /// Neither side can vouch for it: the node can't read it and 1Password doesn't hold it.
            case lost
            /// 1Password holds it; the node no longer needs it (kept, never removed).
            case retired
        }

        public struct Line: Sendable, Equatable, Identifiable {
            public var id: Int { version }
            public let version: Int
            public let nodeCheck: String?
            public let backupCheck: String?
            public let verdict: Verdict
        }

        /// Newest first.
        public let lines: [Line]

        /// Every needed version is in 1Password with the node's key check (or restorable), and none differs.
        public var isComplete: Bool {
            lines.allSatisfy { [.matches, .restorable, .retired].contains($0.verdict) }
        }

        public var hasConflict: Bool { lines.contains { $0.verdict == .differs } }
    }

    /// Compares 1Password's stored versions and key checks with the node's.
    public static func verify(daemon: DaemonKeyStatus, item: BackupItem?) -> Verification {
        var nodeChecks = daemon.neededKeyChecks
        if let check = daemon.keyCheck { nodeChecks[daemon.version] = check }
        let required = Set(daemon.requiredVersions)
        let stored = Dictionary((item?.versions ?? []).map { ($0.version, $0.keyCheck) }, uniquingKeysWith: { a, _ in a })
        let all = required.union(stored.keys).sorted(by: >)
        let lines = all.map { version -> Verification.Line in
            let node = nodeChecks[version]
            let backup = stored[version]
            let verdict: Verification.Verdict
            switch (required.contains(version), node, backup) {
            case (false, _, _): verdict = .retired
            case (true, .some(let n), .some(let b)): verdict = n == b ? .matches : .differs
            case (true, nil, .some): verdict = .restorable
            case (true, .some, nil): verdict = .missingFromBackup
            case (true, nil, nil): verdict = .lost
            }
            return .init(version: version, nodeCheck: node, backupCheck: backup, verdict: verdict)
        }
        return Verification(lines: lines)
    }

    // MARK: 2. Export to a file

    /// Every version 1Password holds for the node's copy as the `vh vault keys export` JSON for one vault (pretty
    /// enough to read, not indented): the row's item's, and versions only another item recording this node's copy
    /// holds (``VaultKeyRow/recoverySources``). The caller writes it with ``SecretFile/write(_:to:)`` and drops it.
    public func exportDocument(_ row: VaultKeyRow, in vault: OnePasswordVault, exportedBy: String) async throws -> SecretBytes {
        guard row.item != nil else { throw RestoreError.noBackup }
        let set = try Self.keySet(try await reveal(row.restorePlan(nil), row: row, in: vault), row: row)
        let writer = SecretJSONWriter(capacity: 1024 + set.versions.count * 160)
        set.write(to: writer, exportedBy: exportedBy)
        return writer.finish()
    }

    // MARK: 3. Import to the node

    public enum ImportOutcome: Sendable, Equatable {
        /// The daemon answered. `keyAvailable` in it says whether the vault runs again; versions it couldn't prove are
        /// the vault's own come back `needs_salvage` (`needsSalvage`), versions it never had `refused`.
        case imported(VaultKeyImportReport)
        /// The daemon would write and wants the vault's name typed; `message` says what it would write.
        case needsConfirmation(message: String)
        case failed(String)
    }

    /// Sends the stored versions the node needs (`vault.keys.import`), with their attestations. Without
    /// `confirmName` the daemon only plans; pass the name the person typed to write. `recover` restores only versions
    /// whose attestation verifies; `salvage` is the separate, explicitly confirmed fallback for the rest. Either
    /// confirmation code is taken as a request for the name. A salvage always asks as a salvage (`vault_key_salvage`),
    /// even when every version turns out restorable; confirming it then only restores (no new key, `salvage` null).
    public func importToNode(
        _ row: VaultKeyRow, on node: KeyBackupNode, in vault: OnePasswordVault, mode: VaultKeyImportMode = .recover,
        confirmName: String?, exportedBy: String
    ) async -> ImportOutcome {
        guard row.item != nil else { return .failed(RestoreError.noBackup.description) }
        // Only what the node needs: its required versions (and what it reports missing) that 1Password holds, in any
        // item that records this node's copy.
        let plan = row.restorePlan(Set(row.daemon.requiredVersions + row.daemon.missingVersions))
        guard !plan.isEmpty else { return .failed(RestoreError.nothingToRestore.description) }

        let set: VaultKeySet
        do {
            // A mirror's copy restores from its core's item as that node recorded it (its own checks and attestations),
            // with the core itself unavailable.
            let revealed = try await reveal(plan, row: row, in: vault)
            // The row's status is this node's: its attestations fill in only for an import to that node.
            set = try Self.keySet(revealed, row: row, nodeAttestations: node.id == row.nodeID)
        } catch let error as RestoreError {
            return .failed(error.description)
        } catch {
            return .failed(KeyBackupWords.onePassword(error))
        }
        if await node.transport.commandSupport(.vaultKeysImport) == .no {
            return .failed(Self.importUnsupported(node: row.nodeName))
        }
        do {
            let result = try await VaultKeyCommands(node.transport).importKeys(
                set, mode: mode, confirmName: confirmName, exportedBy: exportedBy)
            return .imported(result)
        } catch .needsConfirmation(let code, let message) where VaultKeyImportMode.confirmationCodes.contains(code) {
            return .needsConfirmation(message: message)
        } catch {
            return .failed(Self.words(error, node: row.nodeName))
        }
    }

    // MARK: 4. Store what the node proved

    /// After a recover: stores in 1Password the node's attestations of the versions it just restored on them
    /// (`restored`: the daemon verified each against the key sent) where 1Password had none, so the backup restores
    /// on its own from now on. Metadata only (`item.attest`); no key moves. nil when there is nothing to store.
    public func storeAttestations(
        restoredBy report: VaultKeyImportReport, row: VaultKeyRow, in vault: OnePasswordVault
    ) async -> AttestationWriteBack? {
        guard report.vaultID == row.vaultID else { return nil }
        let restored = Set(report.versions.filter { $0.outcome == VaultKeyImportReport.Version.Outcome.restored }
            .map { Int($0.version) })
        let versions = row.attestationSources.filter { $0.source == .node && restored.contains($0.version) }.map(\.version)
        guard let update = row.attestationUpdate(versions: versions, in: vault) else { return nil }
        do {
            let outcome = try await store.attest(update)
            return .stored(versions: outcome.stored)
        } catch {
            return .failed(KeyBackupWords.onePassword(error))
        }
    }

    public enum AttestationWriteBack: Sendable, Equatable {
        /// 1Password now holds the node's attestation of these versions (empty: it already held its own).
        case stored(versions: [Int])
        case failed(String)
    }

    static func words(_ error: WsError, node: String) -> String {
        switch error {
        case .denied: "This account may not import vault keys on \(node) (it needs the encryption-key Export permission)."
        case .invalid(let message): "\(node) refused the keys: \(message)"
        case .conflict(let message): "\(node) refused the keys: \(message)"
        case .refused("import_requires_device", let message), .needsConfirmation("import_requires_device", let message):
            message
        default: KeyBackupWords.unsupported(error) ? importUnsupported(node: node) : KeyBackupWords.node(error)
        }
    }

    /// The node's Vaulthalla has no `vault.keys.import`.
    static func importUnsupported(node: String) -> String {
        "\(node) runs a Vaulthalla without key import (vault.keys.import). Update it first."
    }

    /// Reveals each item's share of `plan`, as this node's copy (its own item, or the placement another item records).
    private func reveal(_ plan: [(source: RecoverySource, versions: [Int])], row: VaultKeyRow,
                        in vault: OnePasswordVault) async throws -> [RevealedKeys] {
        var revealed: [RevealedKeys] = []
        for (source, versions) in plan {
            revealed.append(try await store.reveal(onePasswordVaultID: vault.id, itemID: source.view.itemID,
                                                   versions: versions, placement: row.placementRef(for: source)))
        }
        return revealed
    }

    static func keySet(_ revealed: RevealedKeys, row: VaultKeyRow, nodeAttestations: Bool = true) throws -> VaultKeySet {
        try keySet([revealed], row: row, nodeAttestations: nodeAttestations)
    }

    /// The revealed versions, from one item or more, as a key set for the row's vault; refuses an item for another node
    /// or vault, and a version two items reveal. The current version is the newest any of them names. A version
    /// 1Password stored without a well-formed attestation gets the node's record of it
    /// (``VaultKeyRow/importAttestation(_:stored:)``) when `nodeAttestations`.
    static func keySet(_ revealed: [RevealedKeys], row: VaultKeyRow, nodeAttestations: Bool = true) throws -> VaultKeySet {
        for part in revealed where part.nodeID != row.backupNodeID || part.vaultUUID != String(row.vaultID) {
            throw RestoreError.wrongItem
        }
        let versions = revealed.flatMap(\.versions).sorted { $0.version > $1.version }
        guard !versions.isEmpty else { throw RestoreError.nothingToRestore }
        guard Set(versions.map(\.version)).count == versions.count else { throw RestoreError.wrongItem }
        let current = revealed.map(\.currentVersion).max() ?? 0
        return VaultKeySet(
            vaultID: row.vaultID, vaultName: row.vaultName, currentVersion: current,
            versions: versions.map {
                .init(version: $0.version, key: $0.key, keyCheck: $0.keyCheck,
                      reason: $0.version == current ? "current" : nil,
                      attestation: nodeAttestations ? row.importAttestation($0.version, stored: $0.attestation).attestation
                          : $0.attestation)
            })
    }

    public enum RestoreError: Error, Sendable, CustomStringConvertible {
        case noBackup
        case wrongItem
        case nothingToRestore

        public var description: String {
            switch self {
            case .noBackup: "1Password holds no backup of this vault."
            case .wrongItem: "The 1Password item belongs to another node or vault; nothing was sent."
            case .nothingToRestore: "1Password holds none of the key versions the node needs."
            }
        }
    }
}

/// Writes key material to a file the user chose: created with mode 0600 (never wider, even briefly), written from
/// the `SecretBytes` buffer itself, synced, closed.
public enum SecretFile {
    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let description: String
    }

    public static func write(_ secret: SecretBytes, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure(description: "Couldn't create \(url.lastPathComponent): \(errnoText())") }
        defer { close(fd) }
        // An existing file keeps its mode through O_TRUNC: narrow it.
        guard fchmod(fd, 0o600) == 0 else { throw Failure(description: "Couldn't restrict the file: \(errnoText())") }
        try secret.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Failure(description: "Couldn't write \(url.lastPathComponent): \(errnoText())")
                }
                offset += written
            }
        }
        guard fsync(fd) == 0 else { throw Failure(description: "Couldn't save \(url.lastPathComponent): \(errnoText())") }
    }

    private static func errnoText() -> String { String(cString: strerror(errno)) }
}
