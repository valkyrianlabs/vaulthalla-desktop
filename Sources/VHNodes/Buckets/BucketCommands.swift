public import VHContract
public import VHTransport

/// The bucket commands that start or end something and need a person's approval (step-up family `keys`): moving a local
/// vault to its first bucket, adding another, removing one, and ending one of those early. Each is answered with this
/// Mac's approval key for the node through ``DeviceApproval/send(_:payload:signer:context:expecting:via:)``, and only
/// for exactly the target the server names for this command and this vault. Estimates and reports need no approval and
/// go through ``NodeQueries``.
public struct BucketCommands: Sendable {
    public enum Outcome<Answer: Sendable>: Sendable {
        case done(Answer)
        /// The node has no approval key from this Mac, or takes only a console approval.
        case needsApprovalKey
        /// The Touch ID, Apple Watch or password prompt was dismissed: nothing was sent again.
        case cancelled
        /// The server refused; ``BucketRefusal`` has words for its code.
        case refused(WsError)
        /// Nothing was sent, in plain words.
        case failed(String)
    }

    public let transport: any NodeTransport
    public let vaultID: Int64

    public init(_ transport: any NodeTransport, vaultID: Int64) {
        self.transport = transport
        self.vaultID = vaultID
    }

    /// Moves a local vault to its first bucket, or takes a move that stopped up again. The server checks everything before
    /// it asks for the approval, so a refusal costs none.
    public func attach(_ payload: Ws.Vault.Remote.Attach.Payload, signer: (any ApprovalSigner)?,
                       context: ApprovalContext?) async -> Outcome<WsModel.VaultRemoteStatus> {
        var payload = payload
        payload.vaultID = vaultID
        return await send(Ws.Vault.Remote.Attach.self, payload, signer, context)
    }

    /// Starts adding the bucket whose estimate `payload` asked for.
    public func add(_ payload: Ws.Vault.Remote.Add.Payload, signer: (any ApprovalSigner)?,
                    context: ApprovalContext?) async -> Outcome<WsModel.VaultRemoteAdd> {
        var payload = payload
        payload.vaultID = vaultID
        payload.start = true
        return await send(Ws.Vault.Remote.Add.self, payload, signer, context)
    }

    /// Starts removing a bucket. `payload` carries the vault's name as the person typed it; without it the server only
    /// reports.
    public func remove(_ payload: Ws.Vault.Remote.Remove.Payload, signer: (any ApprovalSigner)?,
                       context: ApprovalContext?) async -> Outcome<WsModel.VaultRemoteRemoval> {
        var payload = payload
        payload.vaultID = vaultID
        return await send(Ws.Vault.Remote.Remove.self, payload, signer, context)
    }

    /// Ends what is unfinished before the vault switched: a removal (the bucket stays) or the move to a first bucket (what
    /// was uploaded is deleted). `confirm` is the vault's name as the person typed it.
    public func abort(confirm: String, signer: (any ApprovalSigner)?,
                      context: ApprovalContext?) async -> Outcome<Ws.Vault.Remote.Abort.Response> {
        await send(Ws.Vault.Remote.Abort.self, .init(vaultID: vaultID, confirm: confirm), signer, context)
    }

    private func send<R: WsRequest>(_ request: R.Type, _ payload: R.Payload, _ signer: (any ApprovalSigner)?,
                                    _ context: ApprovalContext?) async -> Outcome<R.Response> {
        let target = "\(R.command.rawValue):\(vaultID)"
        do {
            return .done(try await DeviceApproval.send(request, payload: payload, signer: signer, context: context,
                                                       expecting: { $0 == target }, via: transport))
        } catch let error as DeviceApprovalError {
            return switch error {
            case .consoleApprovalRequired, .keyUnavailable: .needsApprovalKey
            case .payloadMismatch:
                .failed("The approval the node asked for doesn't match this vault, so nothing was signed or changed.")
            case .notApproved(let state): .failed("The approval was \(state), so nothing was changed.")
            }
        } catch let error as WsError {
            if error.code == "approval_key_unavailable" { return .needsApprovalKey }
            if case .cancelled = error { return .cancelled }
            return .refused(error)
        } catch {
            if error is CancellationError || PresenceAwareOpener.isUserCancel(error) { return .cancelled }
            return .failed("This Mac couldn't sign the approval, so nothing was changed.")
        }
    }
}
