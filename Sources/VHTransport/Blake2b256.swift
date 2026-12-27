public import Foundation

/// BLAKE2b-256 (RFC 7693), unkeyed and incremental: the digest `fs.replace.check` compares contents by. CryptoKit has no
/// BLAKE2. Never for keys or secrets: those stay in the native libraries.
public struct Blake2b256: Sendable {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]
    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]
    private static let order: [Int] = (0..<12).flatMap { sigma[$0 % 10] }
    private static let block = 128

    private var state: [UInt64]
    private var pending: [UInt8] = []
    private var total: UInt64 = 0

    public init() {
        state = Self.iv
        state[0] ^= 0x0101_0000 ^ 32
    }

    public mutating func update(_ data: some DataProtocol) {
        for region in data.regions {
            region.withUnsafeBytes { update($0) }
        }
    }

    private mutating func update(_ bytes: UnsafeRawBufferPointer) {
        var at = 0
        while at < bytes.count {
            if pending.count == Self.block {
                total &+= UInt64(Self.block)
                pending.withUnsafeBytes { Self.compress(&state, $0, total, last: false) }
                pending.removeAll(keepingCapacity: true)
            }
            // Whole blocks straight from the input; the last one waits, as it may be the final one.
            while pending.isEmpty, bytes.count - at > Self.block {
                total &+= UInt64(Self.block)
                Self.compress(&state, UnsafeRawBufferPointer(rebasing: bytes[at..<at + Self.block]), total, last: false)
                at += Self.block
            }
            let count = min(Self.block - pending.count, bytes.count - at)
            pending.append(contentsOf: bytes[at..<at + count])
            at += count
        }
    }

    public consuming func finalize() -> String {
        total &+= UInt64(pending.count)
        pending.append(contentsOf: repeatElement(0, count: Self.block - pending.count))
        pending.withUnsafeBytes { Self.compress(&state, $0, total, last: true) }
        return state.prefix(4).map { word in
            (0..<8).map { shift in
                let byte = UInt8(truncatingIfNeeded: word >> (8 * UInt64(shift)))
                return (byte < 16 ? "0" : "") + String(byte, radix: 16)
            }.joined()
        }.joined()
    }

    private static func compress(_ state: inout [UInt64], _ data: UnsafeRawBufferPointer, _ total: UInt64, last: Bool) {
        withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 32) { words in
            // 0..<16: the working vector, 16..<32: the message.
            for i in 0..<8 {
                words[i] = state[i]
                words[i + 8] = iv[i]
            }
            words[12] ^= total
            if last { words[14] = ~words[14] }
            for i in 0..<16 { words[16 + i] = UInt64(littleEndian: data.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) }
            func mix(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: Int, _ y: Int) {
                words[a] = words[a] &+ words[b] &+ words[16 + x]
                words[d] = rotate(words[d] ^ words[a], 32)
                words[c] = words[c] &+ words[d]
                words[b] = rotate(words[b] ^ words[c], 24)
                words[a] = words[a] &+ words[b] &+ words[16 + y]
                words[d] = rotate(words[d] ^ words[a], 16)
                words[c] = words[c] &+ words[d]
                words[b] = rotate(words[b] ^ words[c], 63)
            }
            order.withUnsafeBufferPointer { s in
                for r in stride(from: 0, to: 192, by: 16) {
                    mix(0, 4, 8, 12, s[r], s[r + 1])
                    mix(1, 5, 9, 13, s[r + 2], s[r + 3])
                    mix(2, 6, 10, 14, s[r + 4], s[r + 5])
                    mix(3, 7, 11, 15, s[r + 6], s[r + 7])
                    mix(0, 5, 10, 15, s[r + 8], s[r + 9])
                    mix(1, 6, 11, 12, s[r + 10], s[r + 11])
                    mix(2, 7, 8, 13, s[r + 12], s[r + 13])
                    mix(3, 4, 9, 14, s[r + 14], s[r + 15])
                }
            }
            for i in 0..<8 { state[i] ^= words[i] ^ words[i + 8] }
        }
    }

    private static func rotate(_ word: UInt64, _ bits: UInt64) -> UInt64 { (word >> bits) | (word << (64 - bits)) }

    /// A file's digest, read a megabyte at a time. nil when it can't be read or the task was cancelled.
    @concurrent
    public static func digest(of file: URL) async -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hash = Blake2b256()
        while !Task.isCancelled {
            guard let more = try? autoreleasepool(invoking: { () throws -> Bool in
                guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
                hash.update(data)
                return true
            }) else { return nil }
            if !more { return hash.finalize() }
        }
        return nil
    }
}
