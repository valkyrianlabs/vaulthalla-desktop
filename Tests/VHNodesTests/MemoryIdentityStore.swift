import Foundation
import Security
import VHIdentity

/// Device identities in memory, with ``DeviceIdentityStore``'s contract (one identity per tag, a pending slot during a
/// rotation, the same errors), so `DeviceKeys`, the credential reader, sessions and pairing run without the Keychain.
/// What the real Keychain does with an identity is VHIdentityTests' integration test.
///
/// Its identities are real: a P-256 key made in memory, its ``DeviceCertificate`` and a `SecIdentity` of the two, so
/// SPKI hashes, device ids, certificates and rotation proofs are the ones the app computes.
actor MemoryIdentityStore: DeviceIdentityStoring {
    /// false: the store behaves like the data protection keychain in an unsigned build: lookups find nothing, and
    /// creating or deleting throws ``IdentityError/missingEntitlement(operation:)``.
    let entitled: Bool
    private var current: [String: DeviceIdentity] = [:]
    private var next: [String: DeviceIdentity] = [:]

    init(entitled: Bool = true) {
        self.entitled = entitled
    }

    func createIdentity(for nodeTag: String, deviceName: String, backend: KeyBackend = .software,
                        now: Date = .now) throws -> DeviceIdentity {
        try check(nodeTag)
        try requireEntitlement("create \(backend.rawValue) key", backend: backend)
        guard current[nodeTag] == nil else { throw IdentityError.alreadyExists(nodeTag: nodeTag) }
        let made = try TestIdentity.make(nodeTag: nodeTag, deviceName: deviceName, now: now)
        current[nodeTag] = made
        return made
    }

    func identity(for nodeTag: String) throws -> DeviceIdentity? {
        try check(nodeTag)
        return current[nodeTag]
    }

    func deleteIdentity(for nodeTag: String) throws {
        try check(nodeTag)
        try requireEntitlement("delete key")
        next[nodeTag] = nil
        current[nodeTag] = nil
    }

    func rotate(for nodeTag: String, serverSPKISHA256: Data, deviceName: String? = nil, backend: KeyBackend? = nil,
                now: Date = .now) throws -> IdentityRotation {
        guard let current = try identity(for: nodeTag) else { throw IdentityError.notFound(nodeTag: nodeTag) }
        let replacement: DeviceIdentity
        if let pending = next[nodeTag] {
            replacement = pending
        } else {
            try requireEntitlement("create key", backend: backend ?? current.backend)
            replacement = try TestIdentity.make(nodeTag: nodeTag, deviceName: deviceName ?? current.deviceName, now: now)
            next[nodeTag] = replacement
        }
        let proof = try RotationProof.sign(oldKey: current.privateKey, newCertificateDER: replacement.certificateDER,
                                           serverSPKISHA256: serverSPKISHA256, at: now)
        return IdentityRotation(current: current, replacement: replacement, proof: proof)
    }

    func pendingRotation(for nodeTag: String) throws -> DeviceIdentity? {
        try check(nodeTag)
        return next[nodeTag]
    }

    @discardableResult
    func completeRotation(for nodeTag: String) throws -> DeviceIdentity {
        try check(nodeTag)
        guard let pending = next.removeValue(forKey: nodeTag) else {
            throw IdentityError.noPendingRotation(nodeTag: nodeTag)
        }
        current[nodeTag] = pending
        return pending
    }

    func cancelRotation(for nodeTag: String) throws {
        try check(nodeTag)
        guard next.removeValue(forKey: nodeTag) != nil else { throw IdentityError.noPendingRotation(nodeTag: nodeTag) }
    }

    /// The real store's tag rule: 1–128 ASCII characters from `[A-Za-z0-9._:-]`.
    private func check(_ nodeTag: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-:"))
        guard !nodeTag.isEmpty, nodeTag.count <= 128, nodeTag.allSatisfy(\.isASCII),
              nodeTag.unicodeScalars.allSatisfy(allowed.contains)
        else { throw IdentityError.invalidNodeTag(nodeTag) }
    }

    /// Secure Enclave keys can't be made in memory: asking for one fails as it does in an unsigned build.
    private func requireEntitlement(_ operation: String, backend: KeyBackend = .software) throws {
        guard entitled, backend == .software else { throw IdentityError.missingEntitlement(operation: operation) }
    }
}

enum TestIdentity {
    /// A software identity made in memory, never stored: a few milliseconds.
    static func make(nodeTag: String, deviceName: String, now: Date = .now) throws -> DeviceIdentity {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecAttrIsPermanent: false,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw TestFailure("in-memory key generation failed: \(String(describing: error?.takeRetainedValue()))")
        }
        let der = try DeviceCertificate.make(privateKey: key, commonName: DeviceCertificate.commonName(deviceName: deviceName),
                                             now: now)
        return try DeviceIdentity(nodeTag: nodeTag, privateKey: key,
                                  certificate: DeviceCertificate.secCertificate(der: der))
    }
}

/// A fresh in-memory store holding this Mac's key for "node-a", and the key of the node's server.
struct DeviceFixture: Sendable {
    let store: MemoryIdentityStore
    /// The node's server key (only its SPKI is pinned).
    let server: DeviceIdentity
    /// This Mac's key for "node-a".
    let device: DeviceIdentity

    static func make() async throws -> DeviceFixture {
        let store = MemoryIdentityStore()
        let device = try await store.createIdentity(for: "node-a", deviceName: "Test Mac")
        return DeviceFixture(store: store, server: try TestIdentity.make(nodeTag: "daemon", deviceName: "Server"),
                             device: device)
    }
}
