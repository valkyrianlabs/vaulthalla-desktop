import CryptoKit
import Foundation
public import VHContract
public import VHTransport

/// One request that makes this Mac's key-backup grant cover vaults a backup run is about to export (server
/// ops/BackupGrants.cpp). Each is a `device.trust` step-up whose target names exactly what is asked, which this Mac's
/// approval key answers with one Touch ID, Apple Watch or password prompt.
public enum KeyBackupGrantRequest: Sendable, Hashable {
    /// A new grant naming these vaults (`device.backup.grant.create`): this Mac has no live grant on the node.
    case create(vaultIDs: [Int64])
    /// These vaults, and only these, added to the live grant (`device.backup.grant.extend`).
    case extend(grantID: Int64, vaultIDs: [Int64])
    /// A grant the rate cap paused, resumed (`device.backup.grant.confirm`).
    case confirm(grantID: Int64)

    /// What makes `grant` cover every vault in `vaultIDs`, in the order to send it; empty when it already does. No live
    /// grant (none, or the last one revoked) is one create naming them all; a live one is extended with only the vaults
    /// it lacks. A paused grant is confirmed first: the node can't fold that into the extension (another target), so a
    /// run that meets one asks twice.
    public static func covering(_ vaultIDs: [Int64], grant: KeyBackupGrant?) -> [KeyBackupGrantRequest] {
        let wanted = Array(Set(vaultIDs)).sorted()
        guard !wanted.isEmpty else { return [] }
        guard let grant, grant.isLive else { return [.create(vaultIDs: wanted)] }
        let covered = Set(grant.vaultIDs)
        let missing = wanted.filter { !covered.contains($0) }
        var requests: [KeyBackupGrantRequest] = []
        if case .suspended = grant.state { requests.append(.confirm(grantID: grant.id)) }
        if !missing.isEmpty { requests.append(.extend(grantID: grant.id, vaultIDs: missing)) }
        return requests
    }

    /// Whether `target`, what the node's step-up names, is exactly this request, checked before anything is signed:
    /// `device.backup.grant.create:<device row>:<vaults>`, `device.backup.grant.extend:<grant>:<vaults>`,
    /// `device.backup.grant.confirm:<grant>`. A create's device row is the node's (this Mac doesn't know it), so any
    /// positive row passes; the vaults never do unless they are these.
    public func accepts(_ target: String) -> Bool {
        switch self {
        case .create(let ids):
            let prefix = "device.backup.grant.create:"
            guard target.hasPrefix(prefix) else { return false }
            let rest = target.dropFirst(prefix.count)
            guard let colon = rest.firstIndex(of: ":"), let row = Int64(rest[..<colon]), row > 0,
                  String(row) == rest[..<colon]
            else { return false }
            return Self.names(ids, rest[rest.index(after: colon)...])
        case .extend(let grant, let ids):
            let prefix = "device.backup.grant.extend:\(grant):"
            return target.hasPrefix(prefix) && Self.names(ids, target.dropFirst(prefix.count))
        case .confirm(let grant):
            return target == "device.backup.grant.confirm:\(grant)"
        }
    }

    /// A target's vault list: ascending ids joined by commas or, when the target would pass the server's 256
    /// characters, `sha256:` and the first 32 hex digits of that list's SHA-256.
    static func names(_ ids: [Int64], _ text: Substring) -> Bool {
        let list = Array(Set(ids)).sorted().map(String.init).joined(separator: ",")
        if text == list { return true }
        let digest = Hex.encode(Data(SHA256.hash(data: Data(list.utf8))))
        return text == "sha256:" + digest.prefix(32)
    }
}

/// How asking the node for a key-backup grant went.
public enum KeyBackupGrantApproval: Sendable, Equatable {
    /// Every request went through: the grant covers the vaults.
    case approved
    /// The node doesn't take this Mac's approval key for it: it has none from this Mac (`approval_key_unavailable`),
    /// or its step-up offers only a console approval.
    case needsApprovalKey
    /// The Touch ID, Apple Watch or password prompt was cancelled (or not passed): the request it was for wasn't sent
    /// again, so the node changed nothing for it.
    case cancelled
    /// Refused, in plain words.
    case failed(String)
}

/// The `device.backup.grant.*` commands a backup run sends on one node. Reading and revoking for the Overview panel go
/// through ``NodeQueries`` (cached); a run reads fresh. Create, extend and confirm each need a `device.trust` approval,
/// answered here by this Mac's approval key through ``DeviceApproval/send(_:payload:signer:context:expecting:via:)``
/// after the node's target was checked against the request (``KeyBackupGrantRequest/accepts(_:)``).
public struct KeyBackupGrantCommands: Sendable {
    public let transport: any NodeTransport

    public init(_ transport: any NodeTransport) {
        self.transport = transport
    }

    /// This Mac's grants on the node (on a paired device's session, this device's only).
    public func list() async throws(WsError) -> [WsModel.KeyBackupGrant] {
        try await transport.send(Ws.Device.Backup.Grant.List.self, payload: WsNoPayload()).grants
    }

    /// Sends `request`, answering its step-up with `signer` (one prompt). Throws ``DeviceApprovalError``, the node's
    /// `WsError`, or the signer's own error when the prompt was cancelled.
    public func send(_ request: KeyBackupGrantRequest, signer: any ApprovalSigner,
                     context: ApprovalContext) async throws -> KeyBackupGrant {
        let expecting: @Sendable (String) -> Bool = { request.accepts($0) }
        let grant: WsModel.KeyBackupGrant
        switch request {
        case .create(let ids):
            grant = try await DeviceApproval.send(Ws.Device.Backup.Grant.Create.self, payload: .init(vaultIDs: ids),
                                                  signer: signer, context: context, expecting: expecting,
                                                  via: transport).grant
        case .extend(let id, let ids):
            grant = try await DeviceApproval.send(Ws.Device.Backup.Grant.Extend.self,
                                                  payload: .init(grantID: id, vaultIDs: ids), signer: signer,
                                                  context: context, expecting: expecting, via: transport).grant
        case .confirm(let id):
            grant = try await DeviceApproval.send(Ws.Device.Backup.Grant.Confirm.self, payload: .init(grantID: id),
                                                  signer: signer, context: context, expecting: expecting,
                                                  via: transport).grant
        }
        return KeyBackupGrant(grant)
    }

    /// Sends `requests` in order, each answered with one prompt; stops at the first that doesn't go through.
    public func approve(_ requests: [KeyBackupGrantRequest], signer: any ApprovalSigner, context: ApprovalContext,
                        node: String) async -> KeyBackupGrantApproval {
        for request in requests {
            do {
                _ = try await send(request, signer: signer, context: context)
            } catch let error as DeviceApprovalError {
                switch error {
                case .consoleApprovalRequired, .keyUnavailable: return .needsApprovalKey
                case .payloadMismatch: return .failed(KeyBackupGrantCopy.challengeMismatch(node: node))
                case .notApproved(let state): return .failed(KeyBackupGrantCopy.notApproved(state, node: node))
                }
            } catch let error as WsError {
                if error.code == "approval_key_unavailable" { return .needsApprovalKey }
                if case .cancelled = error { return .cancelled }
                // Another run added them in between: they are covered.
                if case .conflict = error, case .extend = request { continue }
                return .failed(KeyBackupGrantCopy.refused(error, node: node))
            } catch {
                // The signer's own error. A dismissed prompt (or a cancelled task) is a cancel; any other failure to
                // sign is said as one, never passed off as the person's choice.
                if error is CancellationError || PresenceAwareOpener.isUserCancel(error) { return .cancelled }
                return .failed(KeyBackupGrantCopy.couldNotSign(node: node))
            }
        }
        return .approved
    }
}
