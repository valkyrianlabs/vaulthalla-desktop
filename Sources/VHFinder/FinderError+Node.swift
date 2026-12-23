public import VHNodes
public import VHReplica
public import VHTransport

/// A node's refusals and failures as ``FinderError``s (``VaultReplica``, ``NodeLink``): the ws contract's, the HTTP
/// lanes' and the credential consumer's.
extension FinderError {
    /// What Finder says for a protected vault this Mac's sign-in hasn't passed the identity check for (the server's
    /// design/core/identity-gates.md): as a sign-in the system asks the person to finish in Vaulthalla, never as a
    /// broken vault. The extension never asks a person itself.
    public static let identityCheckNeeded = FinderError.notAuthenticated(
        "This vault asks for an identity check. Open Vaulthalla to unlock it.")

    /// A ws refusal or failure.
    public init(_ error: WsError, during operation: Operation) {
        // A protected vault's identity check (or checks paused after wrong answers): Finder offers to open
        // Vaulthalla, which runs it; the link stays open, so the vault comes back once the check passed.
        if IdentityCheck.isIdentityOutcome(error), error.code != IdentityCheck.personRequiredCode {
            self = Self.identityCheckNeeded
            return
        }
        switch error {
        case .unauthorized(let text): self = .notAuthenticated(text)
        case .denied(let text):
            self = switch operation {
            case .read: .readNotPermitted(text)
            case .write: .cannotSynchronize(text)
            case .delete: .deletionRejected(text)
            }
        case .notFound: self = .noSuchItem
        case .conflict: self = .filenameCollision
        case .invalid(let text), .contractMismatch(let text): self = .cannotSynchronize(text)
        case .needsConfirmation(_, let text), .refused(_, let text):
            // `device_unknown`: the node refused this key. The credential consumer reloads and decides; until then
            // this Mac can't act for the node.
            self = DeviceRefusal(error) == .deviceUnknown ? .notAuthenticated(text) : .cannotSynchronize(text)
        case .unknownCommand(let text), .stepUpRequired(_, let text): self = .cannotSynchronize(text)
        case .protocolUnsupported: self = .cannotSynchronize(error.message)
        case .timeout: self = .serverUnreachable(error.message)
        case .disconnected: self = .serverUnreachable(error.message)
        case .cancelled: self = .cancelled
        case .error(let text): self = .transient(text)
        }
    }

    /// An HTTP lane failure. A 403 reaching here was already told apart from a revocation (``NodeLink``): it is the
    /// account's access.
    public init(_ error: TransferError, during operation: Operation) {
        switch error {
        case .forbidden:
            self = switch operation {
            case .read: .readNotPermitted(error.message)
            case .write: .cannotSynchronize(error.message)
            case .delete: .deletionRejected(error.message)
            }
        case .notFound: self = .noSuchItem
        case .alreadyExists: self = .filenameCollision
        case .quotaExceeded: self = .insufficientQuota
        case .tooManyEntries: self = .cannotSynchronize(error.message)
        case .busy, .connection, .timeout: self = .serverUnreachable(error.message)
        case .pinMismatch: self = .notAuthenticated(error.message)
        // The server refused this Mac's certificate: as a refused key. This Mac couldn't verify the server: no retry
        // helps (it isn't a network fault).
        case .handshake(.clientRefused): self = .notAuthenticated(error.message)
        case .handshake(.serverNotVerified): self = .cannotSynchronize(error.message)
        case .cancelled: self = .cancelled
        case .disk(let detail): self = .transient(detail)
        case .unexpectedAnswer(let detail): self = .transient(detail)
        // Only in the vault's buckets, and the server says why it won't get it: a retry would only hide the reason.
        case .bucketFetch: self = .cannotSynchronize(error.message)
        case .laneUnavailable, .protocolUnsupported, .fileTooLarge: self = .cannotSynchronize(error.message)
        // A precondition that reaches here wasn't the replica's own check (which reads it as a conflict).
        case .preconditionFailed: self = .filenameCollision
        // Sending the file again works: the system retries.
        case .integrity, .keyRotated, .uploadExpired, .sourceChanged, .sourceVolumeUnavailable:
            self = .transient(error.message)
        case .status(let code, let text):
            if code >= 500 || code == 408 {
                self = .transient(error.message)
            } else if code == 416 {
                self = .versionNoLongerAvailable
            } else {
                // 400, 411, 413 (too large for the server), 428: asking again the same way won't help.
                self = .cannotSynchronize(text.isEmpty ? error.message : text)
            }
        }
    }

    /// A credential consumer's failure: every one means this Mac can't present a key the node accepts.
    public init(_ failure: CredentialFailure) {
        self = .notAuthenticated(failure.description)
    }

    /// Any error from below, as one of these.
    public static func from(_ error: any Error, during operation: Operation) -> FinderError {
        switch error {
        case let error as FinderError: error
        case let error as WsError: FinderError(error, during: operation)
        case let error as TransferError: FinderError(error, during: operation)
        case let error as CredentialFailure: FinderError(error)
        case is CancellationError: .cancelled
        default: .transient(String(describing: error))
        }
    }
}
