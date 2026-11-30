public import Foundation
public import VHContract
public import VHTransport

/// This Mac's **key-backup grant** on one node (server #362; the server's docs/admin/devices.md, "Approvals And
/// Key-Backup Grants"): the vaults whose keys this Mac may back up to 1Password without a prompt, where the grant came
/// from, when it was last used, and whether it still works. The node decides all of it; Desktop only shows it and can
/// revoke it (`device.backup.grant.revoke`, which needs no approval).
public struct KeyBackupGrant: Sendable, Hashable, Identifiable {
    /// How the latest approval of a grant was given (`approved_via`).
    public enum ApprovalMethod: Sendable, Hashable {
        /// This Mac's approval key (Touch ID).
        case thisMac
        /// A Desktop request a person approved in the web console with a passkey.
        case consoleApproval
        /// A passkey in the web console.
        case passkey
        /// A password and an authenticator code in the web console.
        case passwordAndCode
        case other(String)

        init(_ raw: String) {
            switch raw {
            case WsModel.KeyBackupGrant.ApprovedVia.deviceApproval: self = .thisMac
            case WsModel.KeyBackupGrant.ApprovedVia.consoleApproval: self = .consoleApproval
            case WsModel.KeyBackupGrant.ApprovedVia.webauthn: self = .passkey
            case WsModel.KeyBackupGrant.ApprovedVia.passwordTotp: self = .passwordAndCode
            default: self = .other(raw)
            }
        }
    }

    public enum Origin: Sendable, Hashable {
        /// Made (or confirmed) by a person's approval; `via` is nil when the node didn't say how.
        case approved(via: ApprovalMethod?)
        /// Carried over at the server upgrade that introduced grants, with exactly the authority this Mac had then, and
        /// never confirmed since.
        case migrated
        /// An origin this build doesn't know (a newer daemon).
        case other(String)
    }

    /// Why a grant ended (`revoked_reason`).
    public enum RevokeReason: Sendable, Hashable {
        case turnedOff
        case deviceRevoked
        case accountDeactivated
        case exportPermissionLost
        case recoveryCodeSignIn
        case adminReset
        case cliReset
        case deviceIdle
        /// A reason this build doesn't know, or none given.
        case other(String?)

        init(_ raw: String?) {
            typealias R = WsModel.KeyBackupGrant.RevokedReason
            switch raw {
            case R.manual: self = .turnedOff
            case R.deviceRevoked: self = .deviceRevoked
            case R.userInactive: self = .accountDeactivated
            case R.exportPermission: self = .exportPermissionLost
            case R.recoveryCode: self = .recoveryCodeSignIn
            case R.adminReset: self = .adminReset
            case R.cliReset: self = .cliReset
            case R.deviceIdle: self = .deviceIdle
            default: self = .other(raw)
            }
        }
    }

    public enum State: Sendable, Hashable {
        /// Live and not suspended: backups of its vaults need no prompt.
        case active
        /// Paused by the rate cap (more than 60 vault keys exported in an hour): every export needs an approval until
        /// the grant is confirmed again.
        case suspended(since: Date)
        /// Ended. Final: a new grant is a new one.
        case revoked(at: Date, reason: RevokeReason)
        /// Live but not exporting for a reason this build can't tell (a newer daemon). Never shown as active.
        case inactive
    }

    public var id: Int64
    public var origin: Origin
    /// The vaults whose keys this Mac may back up without a prompt, ascending.
    public var vaultIDs: [Int64]
    public var createdAt: Date
    public var confirmedAt: Date?
    public var lastUsedAt: Date?
    public var state: State

    public init(id: Int64, origin: Origin, vaultIDs: [Int64], createdAt: Date, confirmedAt: Date? = nil,
                lastUsedAt: Date? = nil, state: State) {
        self.id = id
        self.origin = origin
        self.vaultIDs = vaultIDs
        self.createdAt = createdAt
        self.confirmedAt = confirmedAt
        self.lastUsedAt = lastUsedAt
        self.state = state
    }

    public init(_ model: WsModel.KeyBackupGrant) {
        let date = { (seconds: Int64) in Date(timeIntervalSince1970: TimeInterval(seconds)) }
        id = model.id
        switch model.origin {
        case WsModel.KeyBackupGrant.Origin.approved: origin = .approved(via: model.approvedVia.map(ApprovalMethod.init))
        case WsModel.KeyBackupGrant.Origin.migrated: origin = .migrated
        default: origin = .other(model.origin)
        }
        vaultIDs = model.vaultIDs
        createdAt = date(model.createdAt)
        confirmedAt = model.confirmedAt.map(date)
        lastUsedAt = model.lastUsedAt.map(date)
        // Revoked wins over suspended (a suspended grant can be revoked), and `active` is the node's word: a grant it
        // doesn't call active is never shown as active.
        if let revokedAt = model.revokedAt {
            state = .revoked(at: date(revokedAt), reason: RevokeReason(model.revokedReason))
        } else if let suspendedAt = model.suspendedAt {
            state = .suspended(since: date(suspendedAt))
        } else {
            state = model.active ? .active : .inactive
        }
    }

    /// Not revoked: it can still be revoked (and, if paused, confirmed again in the web console).
    public var isLive: Bool {
        if case .revoked = state { return false }
        return true
    }

    public var isMigrated: Bool { origin == .migrated }

    /// The grant to show for this Mac out of `device.backup.grant.list`'s answer. On a paired device's session the node
    /// lists that device's grants only: the live one if there is one, else the one that ended last.
    public static func current(in grants: [WsModel.KeyBackupGrant]) -> KeyBackupGrant? {
        let all = grants.map(KeyBackupGrant.init)
        if let live = all.filter(\.isLive).max(by: { $0.id < $1.id }) { return live }
        return all.max { a, b in
            (a.revokedAt ?? .distantPast, a.id) < (b.revokedAt ?? .distantPast, b.id)
        }
    }

    private var revokedAt: Date? {
        if case .revoked(let at, _) = state { return at }
        return nil
    }
}

// MARK: - The node's grants

/// One node's answer about this Mac's key backup, as a page or the Settings line shows it.
public enum KeyBackupGrantStatus: Sendable, Hashable {
    case grant(KeyBackupGrant)
    /// The node answered: this Mac has no grant there.
    case none
    /// The node's Vaulthalla predates grants.
    case unsupported
    /// Not known yet: not connected, not answered, or the read failed.
    case unknown

    /// From the node's list query and what the session negotiated.
    public init(_ response: Ws.Device.Backup.Grant.List.Response?, error: WsError?, support: ProtocolSupport) {
        if support == .no || error?.isUnknownCommand == true {
            self = .unsupported
        } else if let response {
            self = KeyBackupGrant.current(in: response.grants).map(Self.grant) ?? .none
        } else {
            self = .unknown
        }
    }
}

extension NodeQueries {
    /// This Mac's key-backup grants on the node (`device.backup.grant.list`; on a paired device's session, this
    /// device's only).
    public func keyBackupGrants() -> NodeQuery<Ws.Device.Backup.Grant.List> {
        query(Ws.Device.Backup.Grant.List.self)
    }

    /// Whether the node has key-backup grants (yes or no once negotiated; unknown before, or on a legacy node).
    public var keyBackupGrantSupport: ProtocolSupport {
        supports(command: .deviceBackupGrantList)
    }

    /// The node's answer about this Mac's key backup, from the cached list.
    public var keyBackupGrantStatus: KeyBackupGrantStatus {
        let list = keyBackupGrants()
        return KeyBackupGrantStatus(list.value, error: list.error, support: keyBackupGrantSupport)
    }

    /// Revokes the grant: backup from this Mac stops on this node; nothing already stored in 1Password is touched.
    /// Needs no approval. Only a person's click may call this. Answers the revoked grant; the list is refetched.
    public func revokeKeyBackupGrant(_ id: Int64) async -> Result<KeyBackupGrant, WsError> {
        switch await perform(Ws.Device.Backup.Grant.Revoke.self, .init(grantID: id),
                             invalidating: ["device.backup.grant"]) {
        case .success(let response): .success(KeyBackupGrant(response.grant))
        // The contract names no confirmation for it; one that comes anyway is refused here rather than guessed at.
        case .needsConfirmation(let request): .failure(.refused(code: request.code, message: request.message))
        case .failure(let error): .failure(error)
        }
    }
}
