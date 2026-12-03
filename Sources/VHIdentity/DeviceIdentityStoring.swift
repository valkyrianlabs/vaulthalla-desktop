public import Foundation

/// What holds a Mac's device identities, one per node tag, with a pending slot during a rotation:
/// ``DeviceIdentityStore`` (the Keychain) in the app. Callers that only need which identity exists for a tag, and its
/// rotation slots, depend on this instead of the Keychain, so they can be exercised with an in-memory store.
///
/// The contract is ``DeviceIdentityStore``'s: creating over an existing identity throws
/// ``IdentityError/alreadyExists(nodeTag:)``; rotating needs a current identity and reuses a pending replacement;
/// completing or cancelling needs a pending one (``IdentityError/noPendingRotation(nodeTag:)``); deleting removes both
/// slots and succeeds when there is nothing to delete; ``IdentityError/missingEntitlement(operation:)`` means the
/// process can't use this store at all.
public protocol DeviceIdentityStoring: Sendable {
    func createIdentity(for nodeTag: String, deviceName: String, backend: KeyBackend, now: Date) async throws
        -> DeviceIdentity
    func identity(for nodeTag: String) async throws -> DeviceIdentity?
    func deleteIdentity(for nodeTag: String) async throws
    func rotate(for nodeTag: String, serverSPKISHA256: Data, deviceName: String?, backend: KeyBackend?, now: Date)
        async throws -> IdentityRotation
    func pendingRotation(for nodeTag: String) async throws -> DeviceIdentity?
    @discardableResult
    func completeRotation(for nodeTag: String) async throws -> DeviceIdentity
    func cancelRotation(for nodeTag: String) async throws
}

extension DeviceIdentityStore: DeviceIdentityStoring {}
