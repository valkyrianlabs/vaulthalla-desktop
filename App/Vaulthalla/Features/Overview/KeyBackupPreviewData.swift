#if DEBUG
import Foundation
import Synchronization
import VHContract
import VHTransport

/// PREVIEW DATA for this Mac's key-backup grant: on "Home lab" a grant migrated at the upgrade over three vaults, used
/// ten minutes ago; "Studio" has none. Stop Backup revokes it, as the server would.
///
/// `-VHDebugKeyBackup suspended|revoked|recovery|none` starts "Home lab" paused by the rate cap, turned off, revoked by
/// a recovery-code sign-in, or without a grant.
nonisolated enum KeyBackupPreviewData: PreviewFeature {
    private static let now = PreviewData.now

    private static let grant = Mutex<WsModel.KeyBackupGrant?>(initial())

    private static func initial() -> WsModel.KeyBackupGrant? {
        var grant = WsModel.KeyBackupGrant(
            id: 12, deviceID: "3ac2baf6e0d1", deviceName: "This Mac (preview)", origin: "migrated", approvedVia: nil,
            vaultIDs: [1, 2, 3], createdAt: now - 86_400 * 21, lastUsedAt: now - 600, active: true)
        switch UserDefaults.standard.string(forKey: "VHDebugKeyBackup") {
        case "none":
            return nil
        case "suspended":
            grant.origin = "approved"
            grant.approvedVia = "device_approval"
            grant.suspendedAt = now - 1_800
            grant.active = false
        case "revoked":
            grant.revokedAt = now - 3_600
            grant.revokedReason = "manual"
            grant.active = false
        case "recovery":
            grant.revokedAt = now - 86_400
            grant.revokedReason = "recovery_code"
            grant.active = false
        default:
            break
        }
        return grant
    }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any? {
        switch command {
        case .deviceBackupGrantList:
            guard transport.scenario == .full else { return Ws.Device.Backup.Grant.List.Response(grants: []) }
            return Ws.Device.Backup.Grant.List.Response(grants: grant.withLock { $0.map { [$0] } ?? [] })
        case .deviceBackupGrantRevoke:
            let id = (payload as? Ws.Device.Backup.Grant.Revoke.Payload)?.grantID
            let full = transport.scenario == .full
            let result: Result<WsModel.KeyBackupGrant, WsError> = grant.withLock { stored in
                guard full, var current = stored, current.id == id else { return .failure(.notFound("No such grant.")) }
                guard current.revokedAt == nil else { return .failure(.conflict("The grant was already revoked.")) }
                current.revokedAt = now
                current.revokedReason = "manual"
                current.active = false
                stored = current
                return .success(current)
            }
            return Ws.Device.Backup.Grant.Revoke.Response(grant: try result.get())
        default:
            return nil
        }
    }
}
#endif
