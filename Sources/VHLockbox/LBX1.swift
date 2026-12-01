public import CryptoKit
public import Foundation
public import VHCore

/// Lockbox envelopes (vaulthalla-server design/core/lockbox.md, "Envelope LBX1"): what the client's browser seals to
/// the opener's public key. Byte for byte the web page's (`web/src/features/lockbox/seal.ts`); `LBX1VectorsTests`
/// reproduces design/core/lockbox-vectors.json. All integers big-endian.
///
///     offset  len    field
///      0       4     magic "LBX1"
///      4       1     version = 1
///      5       1     suite = 1 (ECDH P-256, HKDF-SHA-256, AES-256-GCM)
///      6       2     reserved = 0
///      8      16     lockbox id (UUID bytes)
///     24      32     SHA-256 of the template's UTF-8 bytes, exactly as stored
///     56      65     ephemeral public key, uncompressed SEC1
///    121    n + 16   AES-256-GCM(key, nonce 0^12, plaintext, AAD = bytes 0 ..< 121)
///
///     key = HKDF-SHA-256(ikm = Z, salt = SHA-256(ephemeral pub ‖ recipient pub), info "vh/lockbox/seal/v1", 32)
///     plaintext = u32 length L ‖ L bytes of payload JSON ‖ zeros; n ∈ buckets, the smallest that fits
public enum LBX1 {
    public static let magic: [UInt8] = Array("LBX1".utf8)
    public static let version: UInt8 = 1
    public static let suite: UInt8 = 1
    public static let headerCount = 121
    public static let tagCount = 16
    public static let publicKeyCount = 65
    public static let buckets = [1024, 4096, 16384, 65536]
    public static let maxPayloadCount = 65536 - 4
    public static let hkdfInfo = Data("vh/lockbox/seal/v1".utf8)

    /// Why an envelope was refused. `reason` is the vectors' name for it.
    public enum Failure: Error, Sendable, Equatable {
        /// Length, magic, version, suite, reserved bytes or ephemeral key form: what the node also checks.
        case structure
        /// Sealed for another lockbox.
        case lockboxMismatch
        /// Sealed for a different template: the node changed what the client was asked.
        case templateMismatch
        /// The recipient public key passed in is not a 65-byte P-256 point.
        case badRecipientKey
        /// The key would not agree (Touch ID cancelled, key gone); the envelope is untouched and may be retried.
        case keyUnavailable(String)
        /// Wrong key, a tampered envelope or an off-curve ephemeral key.
        case decryptFailed
        /// Authenticated, but the length or padding is wrong: the sealer did not follow the format.
        case badPadding

        public var reason: String {
            switch self {
            case .structure: "structure"
            case .lockboxMismatch: "lockbox_mismatch"
            case .templateMismatch: "template_mismatch"
            case .badRecipientKey: "bad_recipient_key"
            case .keyUnavailable: "key_unavailable"
            case .decryptFailed: "decrypt_failed"
            case .badPadding: "bad_padding"
            }
        }
    }

    public enum SealFailure: Error, Sendable, Equatable {
        case badRecipientKey
        case payloadTooLarge
        case cryptoFailed
    }

    /// The envelope's authenticated header, read without a key.
    public struct Header: Sendable, Equatable {
        public let lockboxID: UUID
        public let templateSHA256: Data
        public let ephemeralPublicKey: Data
        /// n, the padded plaintext size.
        public let bucket: Int
    }

    /// SHA-256 of the template's exact UTF-8 bytes (never re-serialized).
    public static func templateSHA256(_ template: String) -> Data { Data(SHA256.hash(data: Data(template.utf8))) }

    /// The structural checks the node makes: length, magic, version, suite, reserved, bucket, ephemeral key form.
    public static func parse(_ envelope: Data) throws(Failure) -> Header {
        try parse([UInt8](envelope))
    }

    /// Opens an envelope. Refuses another lockbox or template before the key is used; returns the payload JSON.
    /// - Parameters:
    ///   - recipientPublicKey: the key's 65-byte public key (part of the HKDF salt).
    ///   - template: the template exactly as this opener created it.
    public static func open(envelope: Data, key: some LockboxOpenerKey, recipientPublicKey: Data, lockboxID: UUID,
                            template: String) throws(Failure) -> SecretBytes {
        let env = [UInt8](envelope)
        let header = try parse(env)
        guard constantTimeEqual(Array(uuidBytes(header.lockboxID)), Array(uuidBytes(lockboxID))) else {
            throw .lockboxMismatch
        }
        guard constantTimeEqual(Array(header.templateSHA256), Array(templateSHA256(template))) else {
            throw .templateMismatch
        }
        guard isPublicKey(recipientPublicKey) else { throw .badRecipientKey }
        // An off-curve ephemeral key can only come from tampering: it fails like a bad tag.
        guard isPublicKey(header.ephemeralPublicKey) else { throw .decryptFailed }

        let z = UnsafeMutableRawBufferPointer.allocate(byteCount: 32, alignment: 1)
        z.initializeMemory(as: UInt8.self, repeating: 0)
        defer {
            z.initializeMemory(as: UInt8.self, repeating: 0)
            z.deallocate()
        }
        do {
            try key.agree(header.ephemeralPublicKey, into: z)
        } catch {
            throw .keyUnavailable("\(error)")
        }
        guard z.contains(where: { $0 != 0 }) else { throw .decryptFailed }
        let messageKey = messageKey(z: UnsafeRawBufferPointer(z), ephemeral: header.ephemeralPublicKey,
                                    recipient: recipientPublicKey)
        let headerBytes = Data(env[0..<headerCount])
        guard let box = try? AES.GCM.SealedBox(nonce: zeroNonce, ciphertext: Data(env[headerCount..<(env.count - tagCount)]),
                                               tag: Data(env[(env.count - tagCount)...])),
              var plain = try? AES.GCM.open(box, using: messageKey, authenticating: headerBytes)
        else { throw .decryptFailed }
        defer { plain.resetBytes(in: 0..<plain.count) }
        return try unpad(plain)
    }

    /// Seals `payload` (the payload JSON) to `recipientPublicKey`, as the client's browser does. The ephemeral key is
    /// fresh; `ephemeral` fixes it (the vectors).
    public static func seal(payload: SecretBytes, recipientPublicKey: Data, lockboxID: UUID, template: String,
                            ephemeral: P256.KeyAgreement.PrivateKey? = nil) throws(SealFailure) -> Data {
        guard payload.count <= maxPayloadCount, let bucket = buckets.first(where: { 4 + payload.count <= $0 })
        else { throw .payloadTooLarge }
        var plaintext = [UInt8](repeating: 0, count: bucket)
        defer { plaintext.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
        let length = UInt32(payload.count)
        plaintext[0] = UInt8(length >> 24)
        plaintext[1] = UInt8(length >> 16 & 0xFF)
        plaintext[2] = UInt8(length >> 8 & 0xFF)
        plaintext[3] = UInt8(length & 0xFF)
        payload.withUnsafeBytes { raw in
            plaintext.withUnsafeMutableBytes { out in
                UnsafeMutableRawBufferPointer(rebasing: out[4..<(4 + raw.count)]).copyMemory(from: raw)
            }
        }
        return try sealPlaintext(plaintext, recipientPublicKey: recipientPublicKey, lockboxID: lockboxID,
                                 template: template, ephemeral: ephemeral)
    }

    // MARK: internals (tests reach them)

    /// Seals an already padded plaintext.
    static func sealPlaintext(_ plaintext: [UInt8], recipientPublicKey: Data, lockboxID: UUID, template: String,
                              ephemeral: P256.KeyAgreement.PrivateKey?) throws(SealFailure) -> Data {
        guard isPublicKey(recipientPublicKey),
              let peer = try? P256.KeyAgreement.PublicKey(x963Representation: recipientPublicKey)
        else { throw .badRecipientKey }
        let mine = ephemeral ?? P256.KeyAgreement.PrivateKey()
        let epk = mine.publicKey.x963Representation
        var header = Data(magic)
        header.append(contentsOf: [version, suite, 0, 0])
        header.append(uuidBytes(lockboxID))
        header.append(templateSHA256(template))
        header.append(epk)
        guard let shared = try? mine.sharedSecretFromKeyAgreement(with: peer) else { throw .badRecipientKey }
        let key = shared.withUnsafeBytes { messageKey(z: $0, ephemeral: epk, recipient: recipientPublicKey) }
        guard let sealed = try? AES.GCM.seal(plaintext, using: key, nonce: zeroNonce, authenticating: header)
        else { throw .cryptoFailed }
        return header + sealed.ciphertext + sealed.tag
    }

    static func messageKey(z: UnsafeRawBufferPointer, ephemeral: Data, recipient: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: z), salt: hkdfSalt(ephemeral: ephemeral, recipient: recipient),
                               info: hkdfInfo, outputByteCount: 32)
    }

    static func hkdfSalt(ephemeral: Data, recipient: Data) -> Data { Data(SHA256.hash(data: ephemeral + recipient)) }

    static func uuidBytes(_ id: UUID) -> Data { withUnsafeBytes(of: id.uuid) { Data($0) } }

    static func uuid(_ bytes: ArraySlice<UInt8>) -> UUID {
        let b = Array(bytes)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// A 65-byte uncompressed point on P-256.
    static func isPublicKey(_ key: Data) -> Bool {
        key.count == publicKeyCount && key.first == 0x04 && (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil
    }

    private static let zeroNonce = try! AES.GCM.Nonce(data: Data(count: 12))

    private static func parse(_ env: [UInt8]) throws(Failure) -> Header {
        let bucket = env.count - headerCount - tagCount
        guard buckets.contains(bucket) else { throw .structure }
        guard Array(env[0..<4]) == magic, env[4] == version, env[5] == suite, env[6] == 0, env[7] == 0,
              env[56] == 0x04 else { throw .structure }
        return Header(lockboxID: uuid(env[8..<24]), templateSHA256: Data(env[24..<56]),
                      ephemeralPublicKey: Data(env[56..<headerCount]), bucket: bucket)
    }

    /// Strict: a bucket size, a length that fits, zero padding only.
    private static func unpad(_ plain: Data) throws(Failure) -> SecretBytes {
        let result: SecretBytes? = plain.withUnsafeBytes { raw in
            guard buckets.contains(raw.count) else { return nil }
            let length = Int(raw[0]) << 24 | Int(raw[1]) << 16 | Int(raw[2]) << 8 | Int(raw[3])
            guard length <= raw.count - 4 else { return nil }
            guard !raw[(4 + length)...].contains(where: { $0 != 0 }) else { return nil }
            return SecretBytes(UnsafeRawBufferPointer(rebasing: raw[4..<(4 + length)]))
        }
        guard let result else { throw .badPadding }
        return result
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var acc: UInt8 = 0
        for i in 0..<a.count { acc |= a[i] ^ b[i] }
        return acc == 0
    }
}
