import CryptoKit
import Foundation
import Testing
import VHCore
@testable import VHLockbox

/// vaulthalla-server design/core/lockbox-vectors.json, vendored byte for byte: Resources/SOURCE.json pins its SHA-256.
enum Vectors {
    static let data: Data = {
        let url = Bundle.module.url(forResource: "lockbox-vectors", withExtension: "json", subdirectory: "Resources")!
        return try! Data(contentsOf: url)
    }()
    static var root: [String: Any] { try! JSONSerialization.jsonObject(with: data) as! [String: Any] }
    static var positives: [[String: Any]] { root["vectors"] as! [[String: Any]] }
    static var negatives: [[String: Any]] { root["negative"] as! [[String: Any]] }
    static var recipientPublic: Data { hex(root["recipient_public_hex"]) }
    static var recipientKey: LockboxSoftwareKey { try! LockboxSoftwareKey(storedRepresentation: hex(root["recipient_private_scalar_hex"])) }
}

func hex(_ s: Any?) -> Data {
    let text = s as! String
    var out = Data()
    var i = text.startIndex
    while i < text.endIndex {
        let j = text.index(i, offsetBy: 2)
        out.append(UInt8(text[i ..< j], radix: 16)!)
        i = j
    }
    return out
}

func hexText(_ d: some DataProtocol) -> String { d.map { String(format: "%02x", $0) }.joined() }

func text(_ secret: SecretBytes) -> String { secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } }

struct VendoredVectorsTests {
    @Test func areTheServersCopyByteForByte() throws {
        let url = Bundle.module.url(forResource: "SOURCE", withExtension: "json", subdirectory: "Resources")!
        let source = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        #expect(hexText(Data(SHA256.hash(data: Vectors.data))) == source["sha256"] as? String)
    }

    @Test func constantsMatch() {
        let r = Vectors.root
        #expect(r["format"] as? String == "LBX1")
        #expect(r["hkdf_info"] as? String == String(decoding: LBX1.hkdfInfo, as: UTF8.self))
        #expect(r["buckets"] as? [Int] == LBX1.buckets)
        #expect(r["header_length"] as? Int == LBX1.headerCount)
        #expect(r["tag_length"] as? Int == LBX1.tagCount)
        #expect(Vectors.recipientKey.publicKey == Vectors.recipientPublic)
    }
}

/// A key that records whether it was asked, and can fail like a cancelled Touch ID prompt.
final class RecordingKey: LockboxOpenerKey, @unchecked Sendable {
    let inner: LockboxSoftwareKey
    let fail: Bool
    var used = false
    init(_ inner: LockboxSoftwareKey, fail: Bool = false) {
        self.inner = inner
        self.fail = fail
    }
    func agree(_ ephemeral: Data, into z: UnsafeMutableRawBufferPointer) throws {
        used = true
        if fail { throw CancellationError() }
        try inner.agree(ephemeral, into: z)
    }
}

struct LBX1VectorsTests {
    @Test func reproducesEveryPositiveVector() throws {
        #expect(Vectors.positives.count >= 3)
        for v in Vectors.positives {
            let name = v["name"] as! String
            let template = v["template"] as! String
            let id = UUID(uuidString: v["lockbox_id"] as! String)!
            let payload = v["payload_json"] as! String
            #expect(hexText(LBX1.templateSHA256(template)) == v["template_sha256_hex"] as? String, "\(name): template hash")

            let ephemeral = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(v["ephemeral_private_scalar_hex"]))
            #expect(hexText(ephemeral.publicKey.x963Representation) == v["ephemeral_public_hex"] as? String)
            let sealed = try LBX1.seal(payload: SecretBytes(Array(payload.utf8)), recipientPublicKey: Vectors.recipientPublic,
                                       lockboxID: id, template: template, ephemeral: ephemeral)
            #expect(hexText(sealed) == v["envelope_hex"] as? String, "\(name): seal")
            #expect(sealed.count == v["envelope_length"] as? Int)
            #expect(hexText(sealed.prefix(LBX1.headerCount)) == v["header_hex"] as? String)

            let header = try LBX1.parse(hex(v["envelope_hex"]))
            #expect(header.lockboxID == id)
            #expect(header.bucket == v["bucket"] as? Int)
            #expect(hexText(header.ephemeralPublicKey) == v["ephemeral_public_hex"] as? String)

            // The derivation's intermediate values.
            var z = [UInt8](repeating: 0, count: 32)
            try z.withUnsafeMutableBytes { try Vectors.recipientKey.agree(header.ephemeralPublicKey, into: $0) }
            #expect(hexText(z) == v["shared_secret_hex"] as? String, "\(name): Z")
            #expect(hexText(LBX1.hkdfSalt(ephemeral: header.ephemeralPublicKey, recipient: Vectors.recipientPublic))
                == v["hkdf_salt_hex"] as? String)
            let key = z.withUnsafeBytes {
                LBX1.messageKey(z: $0, ephemeral: header.ephemeralPublicKey, recipient: Vectors.recipientPublic)
            }
            #expect(key.withUnsafeBytes { hexText(Data($0)) } == v["aes_key_hex"] as? String, "\(name): key")

            let opened = try LBX1.open(envelope: hex(v["envelope_hex"]), key: Vectors.recipientKey,
                                       recipientPublicKey: Vectors.recipientPublic, lockboxID: id, template: template)
            #expect(text(opened) == payload, "\(name): open")
            #expect(opened.count == v["payload_length"] as? Int)
        }
    }

    @Test func refusesEveryNegativeVector() throws {
        #expect(Vectors.negatives.count >= 6)
        for v in Vectors.negatives {
            let name = v["name"] as! String
            let key = RecordingKey(Vectors.recipientKey)
            do {
                _ = try LBX1.open(envelope: hex(v["envelope_hex"]), key: key, recipientPublicKey: Vectors.recipientPublic,
                                  lockboxID: UUID(uuidString: v["lockbox_id"] as! String)!, template: v["template"] as! String)
                Issue.record("\(name): opened")
            } catch {
                #expect(error.reason == v["expect"] as? String, "\(name)")
                if ["structure", "lockbox_mismatch", "template_mismatch"].contains(error.reason) {
                    #expect(!key.used, "\(name): the key was used before the refusal")
                }
            }
        }
    }
}

struct LBX1RoundTripTests {
    let template = #"{"v":1,"title":"T","fields":[{"id":"a","label":"A","kind":"text"}]}"#
    let id = UUID()

    @Test func sealsAndOpensWithAFreshSoftwareKey() throws {
        let key = try LockboxKeys(preferEnclave: false).create()
        #expect(key.kind == .software)
        let payload = #"{"v":1,"fields":{"a":"hello"}}"#
        let env = try LBX1.seal(payload: SecretBytes(Array(payload.utf8)), recipientPublicKey: key.publicKey, lockboxID: id,
                                template: template)
        #expect(env.count == LBX1.headerCount + 1024 + LBX1.tagCount)
        #expect(text(try LBX1.open(envelope: env, key: key.opener, recipientPublicKey: key.publicKey, lockboxID: id,
                                   template: template)) == payload)

        // Reloaded from its stored representation.
        let again = try LockboxKeys(preferEnclave: false).load(kind: .software, storedRepresentation: key.storedRepresentation)
        #expect(again.publicKey == key.publicKey)
        #expect(text(try LBX1.open(envelope: env, key: again.opener, recipientPublicKey: again.publicKey, lockboxID: id,
                                   template: template)) == payload)

        // Fresh ephemeral each time.
        let env2 = try LBX1.seal(payload: SecretBytes(Array(payload.utf8)), recipientPublicKey: key.publicKey, lockboxID: id,
                                 template: template)
        #expect(env2 != env)
    }

    @Test func picksTheSmallestBucket() throws {
        let key = LockboxSoftwareKey()
        for (size, bucket) in [(0, 1024), (1020, 1024), (1021, 4096), (4092, 4096), (4093, 16384), (65532, 65536)] {
            let env = try LBX1.seal(payload: SecretBytes([UInt8](repeating: 0x61, count: size)), recipientPublicKey: key.publicKey,
                                    lockboxID: id, template: template)
            #expect(try LBX1.parse(env).bucket == bucket, "\(size)")
            #expect(try LBX1.open(envelope: env, key: key, recipientPublicKey: key.publicKey, lockboxID: id,
                                  template: template).count == size)
        }
        #expect(throws: LBX1.SealFailure.payloadTooLarge) {
            try LBX1.seal(payload: SecretBytes([UInt8](repeating: 0x61, count: 65533)), recipientPublicKey: key.publicKey,
                          lockboxID: id, template: template)
        }
    }

    @Test func refusesBadRecipientKeys() throws {
        let key = LockboxSoftwareKey()
        var compressed = key.publicKey
        compressed[0] = 0x02
        for bad in [Data(), key.publicKey.prefix(64), compressed, Data([0x04] + [UInt8](repeating: 1, count: 64))] {
            #expect(throws: LBX1.SealFailure.badRecipientKey) {
                try LBX1.seal(payload: SecretBytes([1]), recipientPublicKey: bad, lockboxID: id, template: template)
            }
        }
        let env = try LBX1.seal(payload: SecretBytes([1]), recipientPublicKey: key.publicKey, lockboxID: id, template: template)
        #expect(throws: LBX1.Failure.badRecipientKey) {
            try LBX1.open(envelope: env, key: key, recipientPublicKey: Data(), lockboxID: id, template: template)
        }
        // Another valid key in the salt: does not open.
        #expect(throws: LBX1.Failure.decryptFailed) {
            try LBX1.open(envelope: env, key: key, recipientPublicKey: LockboxSoftwareKey().publicKey, lockboxID: id,
                          template: template)
        }
    }

    @Test func refusesTheWrongKey() throws {
        let env = try LBX1.seal(payload: SecretBytes([1]), recipientPublicKey: Vectors.recipientPublic, lockboxID: id,
                                template: template)
        let other = LockboxSoftwareKey()
        #expect(throws: LBX1.Failure.decryptFailed) {
            try LBX1.open(envelope: env, key: other, recipientPublicKey: Vectors.recipientPublic, lockboxID: id, template: template)
        }
    }

    @Test func reportsAKeyThatWillNotAgree() throws {
        let key = LockboxSoftwareKey()
        let env = try LBX1.seal(payload: SecretBytes([1]), recipientPublicKey: key.publicKey, lockboxID: id, template: template)
        do {
            _ = try LBX1.open(envelope: env, key: RecordingKey(key, fail: true), recipientPublicKey: key.publicKey, lockboxID: id,
                              template: template)
            Issue.record("opened")
        } catch {
            guard case .keyUnavailable = error else { Issue.record("\(error)"); return }
        }
    }

    @Test func refusesBadPaddingAfterAuthentication() throws {
        let key = LockboxSoftwareKey()
        var nonzero = [UInt8](repeating: 0, count: 1024)
        nonzero[3] = 1
        nonzero[4] = 0x61
        nonzero[100] = 1  // padding not zero
        var tooLong = [UInt8](repeating: 0, count: 1024)
        tooLong[2] = 0x04  // L = 1024 > n - 4
        for plaintext in [nonzero, tooLong] {
            let env = try LBX1.sealPlaintext(plaintext, recipientPublicKey: key.publicKey, lockboxID: id, template: template,
                                             ephemeral: nil)
            #expect(throws: LBX1.Failure.badPadding) {
                try LBX1.open(envelope: env, key: key, recipientPublicKey: key.publicKey, lockboxID: id, template: template)
            }
        }
    }

    @Test func refusesStructuralDamage() throws {
        let key = LockboxSoftwareKey()
        let env = try LBX1.seal(payload: SecretBytes([1]), recipientPublicKey: key.publicKey, lockboxID: id, template: template)
        var cases: [Data] = [Data(), env.prefix(LBX1.headerCount), env + Data([0])]
        for at in [0, 4, 5, 6, 56] {
            var bad = env
            bad[at] ^= 0x01
            cases.append(bad)
        }
        for bad in cases {
            #expect(throws: LBX1.Failure.structure) { try LBX1.parse(bad) }
        }
    }
}
