import Foundation
import Testing
@testable import VHTransport

/// Against Python's hashlib: hashlib.blake2b(bytes(i % 251 for i in range(n)), digest_size=32).
@Suite struct Blake2b256Tests {
    private static let known: [(Int, String)] = [
        (0, "0e5751c026e543b2e8ab2eb06099daa1d1e5df47778f7787faab45cdf12fe3a8"),
        (3, "3d8c3d594928271f44aad7a04b177154806867bcf918e1549c0bc16f9da2b09b"),
        (127, "f2fe67ff342e21b8f45e8f2e0bcd1d9243245d50ee6c78042e9c491388791c72"),
        (128, "c3582f71ebb2be66fa5dd750f80baae97554f3b015663c8be377cfcb2488c1d1"),
        (129, "f7f3c46ba2564ff4c4c162da1f5b605f9f1c4aa6a20652a9f9a337c1a2f5b9c9"),
        (256, "582f782226018ec33076bd8d1c42413530ac7e1126260ffc0f306ba3befc3f24"),
        (1000, "b372d0608f720c8c3dd41e9c8eecb10143b41abe520b616607e754bf79c08331"),
    ]

    private static func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8($0 % 251) }) }

    @Test func matchesTheReference() {
        for (count, expected) in Self.known {
            var hash = Blake2b256()
            hash.update(Self.bytes(count))
            #expect(hash.finalize() == expected, "\(count) bytes")
        }
    }

    @Test func piecesMakeNoDifference() {
        for size in [1, 7, 127, 128, 129, 300] {
            var hash = Blake2b256()
            let data = Self.bytes(1000)
            for at in stride(from: 0, to: 1000, by: size) { hash.update(data[at..<min(at + size, 1000)]) }
            #expect(hash.finalize() == Self.known.last?.1, "in pieces of \(size)")
        }
    }

    @Test func aFileIsReadWhole() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "blake-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.bytes(1000).write(to: file)
        #expect(await Blake2b256.digest(of: file) == Self.known.last?.1)
        #expect(await Blake2b256.digest(of: file.appendingPathExtension("none")) == nil)
    }
}
