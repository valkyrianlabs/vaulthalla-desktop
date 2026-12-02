import CryptoKit
import Foundation
import Security
import Testing
import VHIdentity

/// The switch for the tests that need a real boundary (the Keychain, a TLS stack): off by default, so the default
/// suite touches neither.
enum Integration {
    static var enabled: Bool { ProcessInfo.processInfo.environment["VH_INTEGRATION_TESTS"] == "1" }
}

/// Keychain hygiene for the integration test. Every store gets a namespace unique to the run
/// (`sh.vaulthalla.app.test.<uuid>`), so a test can only ever find, and delete, items it created. Nothing here
/// enumerates or prints other Keychain items.
enum TestKeychain {
    /// Node tags tests may use; cleanup deletes all of them.
    static let nodeTags = ["node-a", "node-b", "server", "client", "stranger"]

    static func namespace() -> String { "sh.vaulthalla.app.test.\(UUID().uuidString.lowercased())" }

    /// Runs `body` with a file-keychain store (the data protection keychain needs entitlements `swift test` lacks),
    /// holding the keychain lock, and deletes everything under its namespace afterwards, also when `body` throws.
    @discardableResult
    static func withStore<R: Sendable>(_ body: (DeviceIdentityStore) async throws -> R) async throws -> R {
        // The file keychain fails key generation and identity matching under concurrent writers
        // ("failed to generate CDSA key"): one store at a time, across every target that writes keys.
        try await KeychainLock.withLock {
            let store = DeviceIdentityStore(configuration: .init(namespace: namespace(), keychain: .fileBased))
            do {
                let result = try await body(store)
                try await cleanUp(store)
                return result
            } catch {
                try? await cleanUp(store)
                throw error
            }
        }
    }

    static func cleanUp(_ store: DeviceIdentityStore) async throws {
        for tag in nodeTags { try await store.deleteIdentity(for: tag) }
    }

    /// True when this process may use the data protection keychain. Reads there succeed (finding nothing) even
    /// without entitlements, so this probes with a delete of a random, never-written tag: it can't match anything,
    /// and an unsigned test runner gets `errSecMissingEntitlement`.
    static var dataProtectionKeychainAvailable: Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrApplicationTag: Data(namespace().utf8),
            kSecUseDataProtectionKeychain: true,
        ]
        return SecItemDelete(query as CFDictionary) != errSecMissingEntitlement
    }

    /// True if the Keychain still holds a private key with `tag` or a certificate whose public-key hash is `hash`.
    /// Both filters are honored by both keychains (`KeychainQueries`).
    static func hasLeftovers(applicationTag tag: String, publicKeyHash hash: Data) -> Bool {
        let key: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: Data(tag.utf8)]
        let certificate: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecAttrPublicKeyHash: hash]
        return SecItemCopyMatching(key as CFDictionary, nil) != errSecItemNotFound
            || SecItemCopyMatching(certificate as CFDictionary, nil) != errSecItemNotFound
    }
}

/// The lock file every test target that writes keys takes (VHMCPTests' integration test too): `swift test` runs all
/// targets in one process and the file keychain fails under concurrent writers. Gives up after 20 s instead of
/// waiting forever.
enum KeychainLock {
    static func withLock<R>(_ body: () async throws -> R) async throws -> R {
        let file = open(FileManager.default.temporaryDirectory.appending(path: "sh.vaulthalla.app.test.keychain.lock").path,
                        O_CREAT | O_RDWR, 0o600)
        guard file >= 0 else { throw TestFailure("the keychain lock file can't be opened") }
        defer { close(file) }
        var attempts = 0
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            attempts += 1
            guard attempts < 2000 else { throw TestFailure("the keychain lock stayed taken for 20 s") }
            try await Task.sleep(for: .milliseconds(10))
        }
        defer { flock(file, LOCK_UN) }
        return try await body()
    }
}

/// A device identity made in memory, never stored (``DeviceIdentity/init(nodeTag:privateKey:certificate:)``).
func memoryIdentity(nodeTag: String, deviceName: String, now: Date = .now) throws -> DeviceIdentity {
    let key = try ephemeralKey()
    let der = try DeviceCertificate.make(privateKey: key, commonName: DeviceCertificate.commonName(deviceName: deviceName),
                                         now: now)
    return try DeviceIdentity(nodeTag: nodeTag, privateKey: key, certificate: DeviceCertificate.secCertificate(der: der))
}

/// An ephemeral (never stored) software P-256 key.
func ephemeralKey() throws -> SecKey {
    let attributes: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits: 256,
        kSecAttrIsPermanent: false,
    ]
    var error: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
        throw TestFailure("ephemeral key generation failed")
    }
    return key
}

/// Imports an uncompressed P-256 point as a public `SecKey`.
func publicKey(x963 point: Data) throws -> SecKey {
    let attributes: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeyClass: kSecAttrKeyClassPublic,
    ]
    guard let key = SecKeyCreateWithData(point as CFData, attributes as CFDictionary, nil) else {
        throw TestFailure("public key import failed")
    }
    return key
}

/// SHA-1 of the uncompressed public point: the Keychain's `kSecAttrPublicKeyHash` for an EC certificate.
func publicKeyHash(_ key: SecKey) throws -> Data {
    let publicKey = try #require(SecKeyCopyPublicKey(key))
    let point = try #require(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
    return Data(Insecure.SHA1.hash(data: point))
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension Data {
    init(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }

    /// `count` bytes counting up from `start` (the test-vector convention in design/pairing.md).
    static func counting(from start: UInt8, count: Int = 32) -> Data {
        Data((0..<count).map { start &+ UInt8($0) })
    }
}
