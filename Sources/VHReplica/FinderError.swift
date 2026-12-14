import Foundation

/// Why a File Provider call failed, in the File Provider's terms (`NSFileProviderError`, a Cocoa permission error, or
/// a transient failure the system retries). The extension turns each case into the `NSError` the system expects;
/// ``posixCode`` is the underlying error a POSIX caller sees.
///
/// The server decides; VHFinder only translates its refusals (`init(_:during:)` from a `WsError` or a `TransferError`)
/// and the credential consumer's (`init(_:)`). The engine-backed replica of a vault this Mac holds maps the engine's.
public enum FinderError: Error, Hashable, Sendable, CustomStringConvertible {
    /// This Mac can't act for the node: not paired, revoked (a refusal that survived reloading the credentials), the
    /// key missing, or the server's key not the pinned one. Fail closed; the system backs off until signalled.
    case notAuthenticated(String)
    /// No connection to the node, or it didn't answer in time. The system retries.
    case serverUnreachable(String)
    /// The item isn't on the server (or not visible to this account any more).
    case noSuchItem
    /// Something with that name is already there.
    case filenameCollision
    case insufficientQuota
    /// The server refused this change, and asking again won't help until something else changes (a permission, a
    /// name the server refuses, a request it can't take). The system shows it and backs off until signalled.
    case cannotSynchronize(String)
    /// Reading refused by the server's access rules (`NSFileReadNoPermissionError`).
    case readNotPermitted(String)
    /// The server refused a delete (or the item changed there since the system's base): the system puts it back.
    case deletionRejected(String)
    /// A non-recursive delete of a folder that isn't empty.
    case directoryNotEmpty
    /// The version asked for isn't the server's any more (a strictly versioned partial read).
    case versionNoLongerAvailable
    /// The upload's base version isn't the server's (the system's fail-on-conflict flow).
    case localVersionConflictingWithServer
    /// The anchor or page isn't this replica's (rebuilt, or from another store): the system re-enumerates.
    case syncAnchorExpired
    /// The item is kept on this Mac only and never sent (symlinks created locally, `.DS_Store`).
    case excludedFromSync
    case cancelled
    /// Anything else; the system retries it.
    case transient(String)

    public var description: String {
        switch self {
        case .notAuthenticated(let why): "not authenticated: \(why)"
        case .serverUnreachable(let why): "server unreachable: \(why)"
        case .noSuchItem: "no such item"
        case .filenameCollision: "filename collision"
        case .insufficientQuota: "insufficient quota"
        case .cannotSynchronize(let why): "cannot synchronize: \(why)"
        case .readNotPermitted(let why): "read not permitted: \(why)"
        case .deletionRejected(let why): "deletion rejected: \(why)"
        case .directoryNotEmpty: "directory not empty"
        case .versionNoLongerAvailable: "version no longer available"
        case .localVersionConflictingWithServer: "local version conflicts with the server's"
        case .syncAnchorExpired: "sync anchor expired"
        case .excludedFromSync: "excluded from sync"
        case .cancelled: "cancelled"
        case .transient(let why): "transient: \(why)"
        }
    }

    /// The errno a POSIX reader or writer sees underneath.
    public var posixCode: Int32 {
        switch self {
        case .notAuthenticated, .readNotPermitted, .deletionRejected: EACCES
        case .serverUnreachable: ETIMEDOUT
        case .noSuchItem: ENOENT
        case .directoryNotEmpty: ENOTEMPTY
        case .filenameCollision: EEXIST
        case .insufficientQuota: ENOSPC
        case .cannotSynchronize: EPERM
        case .versionNoLongerAvailable, .localVersionConflictingWithServer, .syncAnchorExpired: ESTALE
        case .excludedFromSync: ENOTSUP
        case .cancelled: ECANCELED
        case .transient: EIO
        }
    }

    /// What the system was doing, which decides how a refusal reads (a denied read and a denied write are
    /// different File Provider errors).
    public enum Operation: Hashable, Sendable {
        case read, write, delete
    }
}
