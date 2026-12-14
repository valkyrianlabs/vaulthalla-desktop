import Foundation
import VHCore
import VHKeyBackup
import VHOnePassword
import VHVault

/// 1Password as the place This Mac's recovery kits are offered to (design/lite-node.md, step 6): the account and vault
/// set in Settings ▸ 1Password, through the bundled helper Recovery Keys already uses (`kit.save`, `kits.list`,
/// `kit.reveal`). Composed here, in the app: This Mac's space never links the helper. Available means set up in Settings
/// (nothing is asked of 1Password to know it); a save or read still needs 1Password running and unlocked, and may ask
/// for Touch ID.
struct OnePasswordKitKeeper: RecoveryKitKeeper {
    let helper: OnePasswordHelper
    let settings: @MainActor @Sendable () -> OnePasswordSettings

    var place: DesktopVaultKitPlace { .onePassword }

    func isAvailable() async -> Bool { await settings().isConfigured }

    /// `kit.save` into the Vaulthalla vault (the helper reads the item back and compares it before answering), then
    /// `kit.reveal` of that item: the bytes 1Password holds, for the app's own check that they open the vault's envelope.
    func save(_ kit: SecretBytes, uid: String, name: String) async throws -> SecretBytes {
        let s = await settings()
        try await helper.checkAccount(s.account)
        let vault = try await helper.ensureVault(title: s.vaultTitle)
        let saved = try await helper.saveRecoveryKit(onePasswordVaultID: vault.id, vaultUid: uid, vaultName: name, kit: kit)
        return try await helper.revealRecoveryKit(onePasswordVaultID: saved.onePasswordVaultID, itemID: saved.itemID)
    }

    func kits() async throws -> [RecoveryKitListing] {
        let s = await settings()
        try await helper.checkAccount(s.account)
        guard let vault = try await helper.listVaults().first(where: { $0.title == s.vaultTitle }) else { return [] }
        return try await helper.listRecoveryKits(onePasswordVaultID: vault.id).map {
            RecoveryKitListing(id: Self.listingID(vault: $0.onePasswordVaultID, item: $0.id), vaultUid: $0.vaultUid,
                               vaultName: $0.vaultName, savedAt: $0.savedAt)
        }
    }

    func read(_ kit: RecoveryKitListing) async throws -> SecretBytes {
        let parts = kit.id.split(separator: "\u{1F}", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw OnePasswordHelperError.protocolViolation("not a kit of 1Password") }
        try await helper.checkAccount(await settings().account)
        return try await helper.revealRecoveryKit(onePasswordVaultID: parts[0], itemID: parts[1])
    }

    static func listingID(vault: String, item: String) -> String { vault + "\u{1F}" + item }
}

extension RecoveryKeysModel {
    /// Where This Mac offers to save a vault's recovery kit besides a file: 1Password, with the account and vault set in
    /// Settings ▸ 1Password and the helper Recovery Keys uses. nil for PREVIEW DATA's stand-in store.
    var kitKeeper: (any RecoveryKitKeeper)? {
        guard let helper = store as? OnePasswordHelper else { return nil }
        return OnePasswordKitKeeper(helper: helper) { [weak self] in
            self?.settings ?? OnePasswordSettings(account: "")
        }
    }
}
