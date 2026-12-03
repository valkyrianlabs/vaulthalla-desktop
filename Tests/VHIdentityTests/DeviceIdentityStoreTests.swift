import Foundation
import Security
import Testing
@testable import VHIdentity

/// ``DeviceIdentityStore`` and ``DeviceIdentity``. What needs no Keychain runs by default: tag validation, how
/// Keychain statuses map to errors, and assembling an identity from a key and its certificate. The store's whole job
/// is the Keychain, so its round trip is one integration test against the real file keychain (`VH_INTEGRATION_TESTS=1`).
/// The data protection keychain and the Secure Enclave need a team-signed process: `tools/keychain-proof/run.sh`
/// exercises them (valkyrianlabs/vaulthalla-desktop#11).
@Suite struct DeviceIdentityStoreTests {
    /// Worth: a tag with a separator or non-ASCII character could collide with another node's Keychain names; it is
    /// refused before the Keychain is touched.
    @Test(arguments: ["", "a/b", "a#next", "tag with space", "é", String(repeating: "x", count: 129)])
    func rejectsUnsafeNodeTags(_ tag: String) async throws {
        // Never written: the tag is checked before any Keychain call.
        let store = DeviceIdentityStore(configuration: .init(namespace: TestKeychain.namespace(), keychain: .fileBased))
        await #expect(throws: IdentityError.invalidNodeTag(tag)) {
            try await store.createIdentity(for: tag, deviceName: "Test Mac", backend: .software)
        }
        await #expect(throws: IdentityError.invalidNodeTag(tag)) { try await store.identity(for: tag) }
        await #expect(throws: IdentityError.invalidNodeTag(tag)) { try await store.deleteIdentity(for: tag) }
    }

    /// Worth: `errSecMissingEntitlement` must surface as ``IdentityError/missingEntitlement(operation:)``, the case
    /// `DeviceKeys` falls back to a software key on; any other status stays a Keychain error.
    @Test func keychainStatusesMapToIdentityErrors() {
        #expect(IdentityError.keychain("add certificate", errSecMissingEntitlement)
            == .missingEntitlement(operation: "add certificate"))
        #expect(IdentityError.keychain("copy key", errSecInteractionNotAllowed)
            == .keychain(operation: "copy key", status: errSecInteractionNotAllowed))
    }

    /// Worth: an identity carries the SPKI hash the daemon pins (from the certificate, equal to the key's), the device
    /// name without the certificate prefix, a key that signs what the certificate verifies, and a redacted
    /// description; a certificate for another key is refused.
    @Test func anIdentityIsAssembledFromItsKeyAndCertificate() throws {
        let identity = try memoryIdentity(nodeTag: "node-a", deviceName: "Test Mac")
        #expect(identity.backend == .software)
        #expect(identity.deviceName == "Test Mac")
        #expect(identity.deviceID.count == 64)
        #expect(identity.spkiSHA256 == (try spkiSHA256(publicKey: identity.privateKey)))
        #expect(identity.spkiSHA256 == (try spkiSHA256(identity.certificate)))
        #expect(SecCertificateCreateWithData(nil, identity.certificateDER as CFData) != nil)
        #expect(identity.notValidBefore < .now && identity.notValidAfter > .now)
        #expect("\(identity)" == "DeviceIdentity(node: node-a, backend: software, device: \(identity.deviceID))")

        let message = Data("hello".utf8)
        let signature = try #require(
            SecKeyCreateSignature(identity.privateKey, .ecdsaSignatureMessageX962SHA256, message as CFData, nil))
        let certificateKey = try #require(SecCertificateCopyKey(identity.certificate))
        #expect(SecKeyVerifySignature(certificateKey, .ecdsaSignatureMessageX962SHA256, message as CFData, signature, nil))

        let other = try ephemeralKey()
        #expect(throws: IdentityError.self) {
            try DeviceIdentity(nodeTag: "node-a", privateKey: other, certificate: identity.certificate)
        }
    }

    /// Worth: only the real Keychain shows an identity stored, read back (paired by the Keychain), rotated through
    /// the pending slot, deleted without leftovers, and the store's refusals (an existing identity, no identity to
    /// rotate, no pending rotation); and that an unsigned process gets `missingEntitlement` from the data protection
    /// keychain, which makes development builds fall back to a software key.
    @Test(.enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"), .timeLimit(.minutes(1)))
    func theKeychainRoundTripsAnIdentity() async throws {
        if !TestKeychain.dataProtectionKeychainAvailable {
            // Nothing is written: key generation is refused first.
            let store = DeviceIdentityStore(configuration: .init(namespace: TestKeychain.namespace(),
                                                                 keychain: .dataProtection))
            let error = await #expect(throws: IdentityError.self) {
                try await store.createIdentity(for: "node-a", deviceName: "Test Mac", backend: .software)
            }
            guard case .missingEntitlement = error else {
                Issue.record("expected missingEntitlement, got \(String(describing: error))")
                return
            }
        }

        try await TestKeychain.withStore { store in
            let namespace = await store.configuration.namespace
            let server = Data.counting(from: 0x00)
            #expect(try await store.identity(for: "node-a") == nil)
            await #expect(throws: IdentityError.notFound(nodeTag: "node-a")) {
                try await store.rotate(for: "node-a", serverSPKISHA256: server)
            }

            // Created, then read back as the Keychain pairs it.
            let created = try await store.createIdentity(for: "node-a", deviceName: "Test Mac", backend: .software)
            #expect(created.backend == .software)
            #expect(created.deviceName == "Test Mac")
            #expect(created.spkiSHA256 == (try spkiSHA256(publicKey: created.privateKey)))
            let fetched = try #require(try await store.identity(for: "node-a"))
            #expect(fetched.spkiSHA256 == created.spkiSHA256)
            #expect(fetched.certificateDER == created.certificateDER)
            let message = Data("hello".utf8)
            let signature = try #require(
                SecKeyCreateSignature(fetched.privateKey, .ecdsaSignatureMessageX962SHA256, message as CFData, nil))
            let certificateKey = try #require(SecCertificateCopyKey(fetched.certificate))
            #expect(SecKeyVerifySignature(certificateKey, .ecdsaSignatureMessageX962SHA256, message as CFData,
                                          signature, nil))
            await #expect(throws: IdentityError.alreadyExists(nodeTag: "node-a")) {
                try await store.createIdentity(for: "node-a", deviceName: "Test Mac", backend: .software)
            }

            // A second node's identity is independent.
            let other = try await store.createIdentity(for: "node-b", deviceName: "Test Mac", backend: .software)
            #expect(other.spkiSHA256 != created.spkiSHA256)

            // Rotation: the replacement waits in the pending slot; a retry reuses it; completing swaps it in.
            #expect(try await store.pendingRotation(for: "node-a") == nil)
            let rotation = try await store.rotate(for: "node-a", serverSPKISHA256: server)
            #expect(rotation.current.spkiSHA256 == created.spkiSHA256)
            #expect(rotation.replacement.spkiSHA256 != created.spkiSHA256)
            #expect(rotation.replacement.deviceName == "Test Mac")
            #expect(rotation.proof.newSPKISHA256 == rotation.replacement.spkiSHA256)
            let oldPublic = try #require(SecKeyCopyPublicKey(created.privateKey))
            #expect(rotation.proof.isValid(oldPublicKey: oldPublic, serverSPKISHA256: server))
            #expect(try await store.identity(for: "node-a")?.spkiSHA256 == created.spkiSHA256)
            let retry = try await store.rotate(for: "node-a", serverSPKISHA256: server)
            #expect(retry.replacement.spkiSHA256 == rotation.replacement.spkiSHA256)
            let completed = try await store.completeRotation(for: "node-a")
            #expect(completed.spkiSHA256 == rotation.replacement.spkiSHA256)
            #expect(try await store.identity(for: "node-a")?.spkiSHA256 == rotation.replacement.spkiSHA256)
            #expect(try await store.pendingRotation(for: "node-a") == nil)
            #expect(!TestKeychain.hasLeftovers(applicationTag: "\(namespace)/node-a#next",
                                               publicKeyHash: try publicKeyHash(created.privateKey)))

            // Cancelling discards a pending replacement and keeps the current identity.
            let second = try await store.rotate(for: "node-a", serverSPKISHA256: server, deviceName: "Renamed Mac")
            #expect(second.replacement.deviceName == "Renamed Mac")
            try await store.cancelRotation(for: "node-a")
            #expect(try await store.pendingRotation(for: "node-a") == nil)
            #expect(try await store.identity(for: "node-a")?.spkiSHA256 == completed.spkiSHA256)
            await #expect(throws: IdentityError.noPendingRotation(nodeTag: "node-a")) {
                try await store.completeRotation(for: "node-a")
            }

            // Deleted without leftovers; the other node keeps its identity; deleting again is fine.
            let hash = try publicKeyHash(completed.privateKey)
            try await store.deleteIdentity(for: "node-a")
            #expect(try await store.identity(for: "node-a") == nil)
            #expect(try await store.identity(for: "node-b") != nil)
            #expect(!TestKeychain.hasLeftovers(applicationTag: "\(namespace)/node-a", publicKeyHash: hash))
            try await store.deleteIdentity(for: "node-a")
        }
    }
}
