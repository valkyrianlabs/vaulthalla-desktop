import Foundation
import Testing
@testable import VHLockbox

struct LockboxLinkTests {
    var example: String { Vectors.root["link_example"] as! String }
    var token: String { String(example.dropFirst().split(separator: ".")[0]) }

    @Test func reproducesTheVectorLink() throws {
        #expect(LockboxLink.isToken(token))
        #expect("#" + (try LockboxLink.fragment(token: token, publicKey: Vectors.recipientPublic)) == example)
        #expect(LockboxLink.base64URL(Vectors.recipientPublic) == Vectors.root["recipient_public_b64url"] as? String)
        #expect(LockboxLink.keySHA256Hex(Vectors.recipientPublic) == Vectors.root["recipient_public_sha256_hex"] as? String)
        #expect(hexText(LockboxLink.keySHA256(Vectors.recipientPublic)) == Vectors.root["recipient_public_sha256_hex"] as? String)

        for origin in ["https://vh.example.com", "https://vh.example.com/", "https://vh.example.com:8443"] {
            let url = try LockboxLink.url(origin: URL(string: origin)!, token: token, publicKey: Vectors.recipientPublic)
            let base = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
            #expect(url.absoluteString == base + "/lockbox" + example)
            #expect(url.path == "/lockbox")
        }
        let local = try LockboxLink.url(origin: URL(string: "http://localhost:5173")!, token: token,
                                        publicKey: Vectors.recipientPublic)
        #expect(local.absoluteString.hasPrefix("http://localhost:5173/lockbox#vhl_"))
    }

    @Test func refusesBadInputs() {
        let pk = Vectors.recipientPublic
        for origin in ["http://vh.example.com", "ftp://x", "https://vh.example.com/app", "https://vh.example.com?x=1",
                       "https://u:p@vh.example.com", "https://vh.example.com/#f", "file:///tmp"] {
            #expect(throws: LockboxLink.Invalid.origin, "\(origin)") {
                try LockboxLink.url(origin: URL(string: origin)!, token: token, publicKey: pk)
            }
        }
        let goodTail = String(token.dropFirst(41))
        for bad in ["", "vhl_", token + "0", String(token.dropLast()), token.replacingOccurrences(of: "vhl_", with: "vhs_"),
                    String(token.prefix(41)) + "i" + goodTail.dropFirst(),  // i is not Crockford
                    String(token.prefix(41)) + goodTail.uppercased(),
                    String(token.prefix(41)) + "." + goodTail.dropFirst()] {
            #expect(!LockboxLink.isToken(bad), "\(bad)")
            #expect(throws: LockboxLink.Invalid.token) { try LockboxLink.fragment(token: bad, publicKey: pk) }
        }
        #expect(throws: LockboxLink.Invalid.publicKey) { try LockboxLink.fragment(token: token, publicKey: pk.prefix(33)) }
    }

    @Test func linkKeyOpensWhatItSeals() throws {
        let key = try LockboxKeys(preferEnclave: false).create()
        let url = try LockboxLink.url(origin: URL(string: "https://vh.example.com")!, token: token, publicKey: key.publicKey)
        let b64 = String(url.fragment!.split(separator: ".")[1])
        var std = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while std.count % 4 != 0 { std += "=" }
        #expect(Data(base64Encoded: std) == key.publicKey)
        #expect(key.keySHA256Hex == LockboxLink.keySHA256Hex(key.publicKey))
        #expect(key.keySHA256Hex.count == 64)
    }
}
