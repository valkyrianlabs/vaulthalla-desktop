public import CryptoKit
public import Foundation
import LocalAuthentication
import Security

/// The private half of a lockbox (design/core/lockbox.md, "Openers", `device`): whatever can turn an envelope's
/// ephemeral public key into the ECDH shared secret. The one requirement has the same shape as VHCloud's
/// `HolderKey.agree`, so a holder key conforms with an empty extension where both modules are imported.
public protocol LockboxOpenerKey: Sendable {
    /// Z, the 32-byte x coordinate of ECDH with `ephemeral` (65-byte uncompressed P-256 point), written into `z`.
    /// A Secure Enclave key asks for Touch ID or the Mac's password here.
    func agree(_ ephemeral: Data, into z: UnsafeMutableRawBufferPointer) throws
}

public enum LockboxKeyKind: String, Codable, Sendable, Hashable {
    /// In the Secure Enclave; with user presence, every agreement asks for Touch ID or the password.
    case secureEnclave
    /// In software, where there is no Secure Enclave (and in tests): the stored representation is the scalar.
    case software
}

public enum LockboxKeyError: Error, Sendable, Equatable {
    case unusable(String)
}

/// A Secure Enclave P-256 key-agreement key.
public struct LockboxEnclaveKey: LockboxOpenerKey, CustomStringConvertible {
    public let key: SecureEnclave.P256.KeyAgreement.PrivateKey
    public var publicKey: Data { key.publicKey.x963Representation }
    /// The enclave's opaque handle: useless off this Mac's Secure Enclave.
    public var storedRepresentation: Data { key.dataRepresentation }

    public static var isAvailable: Bool { SecureEnclave.isAvailable }

    /// A new key. With `userPresence` every use asks for Touch ID or the password; without it the key takes
    /// CryptoKit's default access (this device, while unlocked), which is all an unsigned build can make.
    public static func create(userPresence: Bool = true) throws(LockboxKeyError) -> LockboxEnclaveKey {
        do {
            guard userPresence else { return LockboxEnclaveKey(key: try SecureEnclave.P256.KeyAgreement.PrivateKey()) }
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                               [.privateKeyUsage, .userPresence], &error)
            else { throw LockboxKeyError.unusable(error.map { "\($0.takeRetainedValue())" } ?? "no access control") }
            return LockboxEnclaveKey(key: try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access))
        } catch let error as LockboxKeyError {
            throw error
        } catch {
            throw .unusable("\(error)")
        }
    }

    /// The key again from its stored representation; `reason` is what the Touch ID prompt says.
    public init(storedRepresentation: Data, reason: String? = nil) throws(LockboxKeyError) {
        let context = LAContext()
        if let reason { context.localizedReason = reason }
        do {
            key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: storedRepresentation,
                                                                   authenticationContext: context)
        } catch {
            throw .unusable("\(error)")
        }
    }

    init(key: SecureEnclave.P256.KeyAgreement.PrivateKey) { self.key = key }

    public func agree(_ ephemeral: Data, into z: UnsafeMutableRawBufferPointer) throws {
        guard z.count >= 32 else { throw LockboxKeyError.unusable("shared secret buffer too small") }
        let shared = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: ephemeral))
        shared.withUnsafeBytes { z.copyMemory(from: $0) }
    }

    public var description: String { "LockboxEnclaveKey(redacted)" }
}

/// A software P-256 key-agreement key, for Macs without a Secure Enclave and for tests.
public struct LockboxSoftwareKey: LockboxOpenerKey, CustomStringConvertible, CustomReflectable {
    public let key: P256.KeyAgreement.PrivateKey
    public var publicKey: Data { key.publicKey.x963Representation }
    /// The 32-byte scalar: keep it only in the keychain.
    public var storedRepresentation: Data { key.rawRepresentation }

    public init() { key = P256.KeyAgreement.PrivateKey() }

    public init(storedRepresentation: Data) throws(LockboxKeyError) {
        do {
            key = try P256.KeyAgreement.PrivateKey(rawRepresentation: storedRepresentation)
        } catch {
            throw .unusable("not a P-256 scalar")
        }
    }

    public func agree(_ ephemeral: Data, into z: UnsafeMutableRawBufferPointer) throws {
        guard z.count >= 32 else { throw LockboxKeyError.unusable("shared secret buffer too small") }
        let shared = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: ephemeral))
        shared.withUnsafeBytes { z.copyMemory(from: $0) }
    }

    public var description: String { "LockboxSoftwareKey(redacted)" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// A lockbox key as made or reloaded: what the app stores (`kind`, `storedRepresentation`, through its
/// `AccountItemStore`), what goes in the link (`publicKey`) and to `lockbox.create` (`keySHA256Hex`), and the key
/// to open the envelope with.
public struct LockboxKey: Sendable, CustomStringConvertible, CustomReflectable {
    public let kind: LockboxKeyKind
    /// The 65-byte uncompressed point.
    public let publicKey: Data
    /// An enclave handle, or a software key's scalar. Never log it.
    public let storedRepresentation: Data
    public let opener: any LockboxOpenerKey

    public init(kind: LockboxKeyKind, publicKey: Data, storedRepresentation: Data, opener: any LockboxOpenerKey) {
        self.kind = kind
        self.publicKey = publicKey
        self.storedRepresentation = storedRepresentation
        self.opener = opener
    }

    /// SHA-256 of the public key: `opener.key_sha256` for `lockbox.create`, lowercase hex.
    public var keySHA256Hex: String { LockboxLink.keySHA256Hex(publicKey) }

    public var description: String { "LockboxKey(\(kind.rawValue), key \(keySHA256Hex.prefix(16))…, redacted)" }
    public var customMirror: Mirror { Mirror(self, children: ["kind": kind, "publicKey": publicKey]) }
}

/// Makes and reloads per-lockbox keys: the Secure Enclave where there is one (every use asking for user presence),
/// software otherwise. Storage is the caller's.
public struct LockboxKeys: Sendable {
    public var preferEnclave: Bool
    public var userPresence: Bool

    public init(preferEnclave: Bool = LockboxEnclaveKey.isAvailable, userPresence: Bool = true) {
        self.preferEnclave = preferEnclave
        self.userPresence = userPresence
    }

    public func create() throws(LockboxKeyError) -> LockboxKey {
        if preferEnclave {
            let key = try LockboxEnclaveKey.create(userPresence: userPresence)
            return LockboxKey(kind: .secureEnclave, publicKey: key.publicKey, storedRepresentation: key.storedRepresentation,
                              opener: key)
        }
        let key = LockboxSoftwareKey()
        return LockboxKey(kind: .software, publicKey: key.publicKey, storedRepresentation: key.storedRepresentation,
                          opener: key)
    }

    /// Reloads a key. An enclave key asks for user presence when it is used (`LBX1.open`), not here.
    public func load(kind: LockboxKeyKind, storedRepresentation: Data, reason: String? = nil) throws(LockboxKeyError)
        -> LockboxKey {
        switch kind {
        case .secureEnclave:
            let key = try LockboxEnclaveKey(storedRepresentation: storedRepresentation, reason: reason)
            return LockboxKey(kind: kind, publicKey: key.publicKey, storedRepresentation: storedRepresentation, opener: key)
        case .software:
            let key = try LockboxSoftwareKey(storedRepresentation: storedRepresentation)
            return LockboxKey(kind: kind, publicKey: key.publicKey, storedRepresentation: storedRepresentation, opener: key)
        }
    }
}
