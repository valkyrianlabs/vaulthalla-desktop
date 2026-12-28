import Foundation
import Testing
@testable import VHCore

@Suite("Sizes")
struct ByteSizeTests {
    private static let gib: Int64 = 1 << 30
    private static let english = Locale(identifier: "en_US")

    // The same table as the server's core/tests/unit/test_size.cpp and web/src/lib/size.test.ts.
    @Test(arguments: [
        (0, "0 B"), (1, "1 B"), (999, "999 B"), (1000, "1 kB"), (1024, "1.02 kB"), (1500, "1.5 kB"), (43008, "43 kB"),
        (999_499, "999 kB"), (999_500, "1 MB"), (1_000_000, "1 MB"), (1_048_576, "1.05 MB"), (9_994_000, "9.99 MB"),
        (9_996_000, "10 MB"), (12_345_678, "12.3 MB"), (99_960_000, "100 MB"), (677_000_000_000, "677 GB"),
        (gib, "1.07 GB"), (10 * gib, "10.7 GB"), (25 * gib, "26.8 GB"), (20_000_000_000, "20 GB"), (1 << 40, "1.1 TB"),
        (5_000_000_000_000_000, "5 PB"),
    ] as [(Int64, String)])
    func `counts in 1000 with three digits that count`(bytes: Int64, text: String) {
        #expect(ByteSize.text(bytes, locale: Self.english) == text)
    }

    @Test func `less than nothing, speeds and other decimal marks`() {
        #expect(ByteSize.text(-10 * Self.gib, locale: Self.english) == "-10.7 GB")
        #expect(ByteSize.rate(14_200_000, locale: Self.english) == "14.2 MB/s")
        #expect(ByteSize.rate(-1, locale: Self.english) == "0 B/s")
        #expect(ByteSize.text(10 * Self.gib, locale: Locale(identifier: "de_DE")) == "10,7 GB")
    }

    @Test(arguments: [
        (25_000_000_000, "25", .gb), (1_500_000_000_000, "1500", .gb), (2_000_000_000_000, "2", .tb), (500_000_000, "500", .mb),
        (25 * gib, "25", .gib), (2 << 40, "2", .tib), (512 << 20, "512", .mib),
    ] as [(Int64, String, ByteUnit)])
    func `a size stands in a field in the unit it is whole in, and comes back to the byte`(bytes: Int64, amount: String, unit: ByteUnit) {
        let entry = SizeEntry(bytes: bytes)
        #expect(entry.amount == amount && entry.unit == unit)
        #expect(entry.bytes == bytes)
    }

    @Test func `what is typed`() {
        var entry = SizeEntry()
        #expect(entry.amount.isEmpty && entry.unit == .gb && entry.bytes == 0 && entry == SizeEntry(bytes: 0))
        (entry.amount, entry.unit) = (" 1.5 ", .tb)
        #expect(entry.bytes == 1_500_000_000_000)
        entry.amount = "1,5"
        #expect(entry.bytes(in: Locale(identifier: "de_DE")) == 1_500_000_000_000)
        #expect(entry.bytes(in: Locale(identifier: "en_US")) == nil)
        for text in ["ten", "-1", "1e30", "."] {
            entry.amount = text
            #expect(entry.bytes == nil, "\(text)")
        }
        #expect(SizeEntry(bytes: 12_345_678_901).amount == "12.346")
    }

    @Test func `units of 1024 are only there for a size that has one, which says what it is`() {
        #expect(SizeEntry(bytes: 25_000_000_000).choices == [.mb, .gb, .tb])
        #expect(SizeEntry(bytes: 25_000_000_000).note == nil)
        #expect(SizeEntry(bytes: 25 * Self.gib).choices == [.mb, .gb, .tb, .gib])
        #expect(SizeEntry(bytes: 25 * Self.gib).note?.contains("26") == true)
    }

    @Test func `the unit of an empty field is no change`() {
        let none = SizeEntry(), old = SizeEntry(bytes: 25 * Self.gib)
        var entry = none
        entry.unit = .tb
        #expect(!entry.differs(from: none))
        entry = old
        #expect(!entry.differs(from: old))
        entry.unit = .gb
        #expect(entry.differs(from: old))
    }
}
