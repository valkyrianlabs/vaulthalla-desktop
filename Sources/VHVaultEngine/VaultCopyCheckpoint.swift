public import Foundation
public import VHRecovery

/// Keep this checkpoint on the owner side, separate from the destination. It grants no access.
/// Recover keys independently before using it. Only the owner decides when to change the active store.
public struct VaultCopyCheckpoint: Sendable, Equatable {
    public let uid: Uid
    public let epoch: UInt64
    public let rootSHA256: String

    /// Re-anchor from ciphertext with a fresh state file. Verify every readable generation through
    /// the shared engine before handing the recovered vault to the caller. No plaintext is cached.
    public func openVerifiedCopy(store: any VaultStore, recoveredKeys: any VaultKeySource,
                                 stateURL: URL, nodeID: String) throws(VaultError) -> Vault {
        guard store.immutableContent, !FileManager.default.fileExists(atPath: stateURL.path) else {
            throw VaultError(local: "copy_state", "Recovery requires immutable storage and a fresh state file.")
        }
        let (vault, info) = try Vault.open(uid: uid, store: store, keys: recoveredKeys, stateURL: stateURL, nodeID: nodeID)
        guard info.anchor == .reanchored, info.epoch == epoch, info.rootSHA256 == rootSHA256 else {
            throw VaultError(local: "copy_checkpoint", "The recovered manifest differs from the copy checkpoint.")
        }
        var pending = try vault.list(vault.rootUID()) + vault.trash()
        var seen = Set<String>()
        while let entry = pending.popLast() {
            guard seen.insert(entry.uid).inserted else { continue }
            switch entry.kind {
            case .directory:
                // The trash listing already includes every trashed descendant.
                if !entry.trashed { pending += try vault.list(entry.uid) }
            case .file:
                try vault.read(entry.uid) { _ in true }
                for version in entry.versions where !version.deleteMarker && version.versionID != entry.versionID {
                    try vault.read(entry.uid, versionID: version.versionID) { _ in true }
                }
            case .symlink, .tombstone: break
            }
        }
        let head = try vault.refresh()
        guard !head.rootMissing, !head.moved, head.epoch == epoch, head.rootSHA256 == rootSHA256 else {
            throw VaultError(local: "copy_changed", "The destination changed during verification.")
        }
        return vault
    }
}
