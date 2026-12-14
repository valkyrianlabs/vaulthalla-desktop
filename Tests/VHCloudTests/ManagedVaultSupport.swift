import Foundation
import VHCore
@testable import VHCloud
@testable import VHVault

// This Mac's vaults over Vaulthalla Cloud, composed as the app composes them (design/lite-node.md, step 4): managed
// storage as the backing, the account recovery key as the recovery custody. The tests of the cloud lifecycle reach the
// managed-storage side through these.

extension DesktopVaults {
    /// The vaults over `client`'s managed storage and `account`'s recovery key; vault and bucket keys in `items` (the
    /// app's shared group in one store).
    static func overCloud(client: CloudClient, account: CloudAccount, items: LeasedAccountItems, container: URL,
                          makeStore: ManagedStorageBacking.StoreFactory? = nil,
                          clock: any DeviceAccessClock = SystemDeviceAccessClock(),
                          accessSettings: DeviceAccess.Settings = .init(), syncSettings: DesktopVaultSession.Settings = .init(),
                          storageWait: TimeInterval = 120) -> DesktopVaults {
        let vaultItems = VaultItems(shared: items)
        return DesktopVaults(
            backing: ManagedStorageBacking(client: client, vaultItems: vaultItems, makeStore: makeStore, clock: clock,
                                           accessSettings: accessSettings),
            custody: AccountKeyCustody(client: client, account: account, items: items),
            vaultItems: vaultItems, container: container, clock: clock, syncSettings: syncSettings, storageWait: storageWait)
    }

    var managed: ManagedStorageBacking { unnamedKeeping!.backing as! ManagedStorageBacking }

    /// ``ManagedStorageBacking/useOwnKey(_:keyID:secret:in:)`` for one of these vaults.
    func useOwnKey(_ uid: String, keyID: String, secret: SecretBytes) async throws(DesktopVaultError) {
        try await managed.useOwnKey(uid, keyID: keyID, secret: secret, in: self)
    }

    nonisolated func hasLeftManagedStorage(_ uid: String) -> Bool {
        (unnamedKeeping!.backing as! ManagedStorageBacking).hasLeftManagedStorage(uid)
    }
}

extension DesktopVaultSession {
    /// The vault's link to managed storage: its bucket key's renewal.
    var access: DeviceAccess { link as! DeviceAccess }

    var accessPhase: DeviceAccess.Phase { get async { await access.phase } }
}
