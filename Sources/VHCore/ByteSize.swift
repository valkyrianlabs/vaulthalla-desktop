public import Foundation

/// Sizes in bytes as text: Desktop's only place that writes one (server #674). They count in 1000 and say kB, MB, GB, TB, PB,
/// as Finder does. The server, `vh` (core/include/units/Size.hpp) and the web console (web/src/lib/size.ts) follow the same
/// rule, and the tests have the same table: a vault has one size everywhere.
public enum ByteSize {
    private static let units = ["B", "kB", "MB", "GB", "TB", "PB"]

    /// Three digits that count and no zeros that don't: "999 B", "1.07 GB", "26.8 GB", "677 GB", "20 GB".
    public static func text(_ bytes: Int64, locale: Locale = .current) -> String {
        guard bytes.magnitude >= 1000 else { return "\(bytes) B" }
        var value = Double(bytes.magnitude)
        var unit = 0
        // 999.5 kB would round to 1000 kB: that is 1 MB.
        while value >= (unit == 0 ? 1000 : 999.5), unit + 1 < units.count {
            value /= 1000
            unit += 1
        }
        var number = String(format: "%.*f", value < 9.995 ? 2 : value < 99.95 ? 1 : 0, value)
        if number.contains(".") {
            while number.last == "0" { number.removeLast() }
            if number.last == "." { number.removeLast() }
        }
        if let mark = locale.decimalSeparator, mark != "." { number.replace(".", with: mark) }
        return "\(bytes < 0 ? "-" : "")\(number) \(units[unit])"
    }

    /// "14.2 MB/s".
    public static func rate(_ bytesPerSecond: Double, locale: Locale = .current) -> String {
        text(Int64(min(max(bytesPerSecond, 0), 1e18).rounded()), locale: locale) + "/s"
    }
}

/// A unit a size is typed in. Those of 1024 are only there for limits from before sizes counted in 1000.
public enum ByteUnit: String, Identifiable, Hashable, Sendable {
    case mb = "MB", gb = "GB", tb = "TB"
    case mib = "MiB", gib = "GiB", tib = "TiB"

    public var id: Self { self }

    public var bytes: Int64 {
        switch self {
        case .mb: 1_000_000
        case .gb: 1_000_000_000
        case .tb: 1_000_000_000_000
        case .mib: 1 << 20
        case .gib: 1 << 30
        case .tib: 1 << 40
        }
    }

    public var countsIn1024: Bool { self == .mib || self == .gib || self == .tib }
}

/// A size as somebody types it: an amount and its unit.
public struct SizeEntry: Hashable, Sendable {
    public var amount: String
    public var unit: ByteUnit

    /// How a saved size stands in the field (nothing for none). A limit from before sizes counted in 1000 is a whole number of
    /// GiB and says so: "10.7 GB" would be a little less than it is.
    public init(bytes: Int64? = nil) {
        guard let bytes, bytes > 0 else { (amount, unit) = ("", .gb); return }
        for unit in [ByteUnit.tb, .gb, .mb, .tib, .gib, .mib] where bytes % unit.bytes == 0 {
            (amount, self.unit) = (String(bytes / unit.bytes), unit)
            return
        }
        unit = bytes < 100_000_000 ? .mb : .gb
        var text = String(format: "%.3f", Double(bytes) / Double(unit.bytes))
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        amount = text
    }

    public var isEmpty: Bool { amount.trimmingCharacters(in: .whitespaces).isEmpty }

    /// 0 for an empty field, nil when it isn't a size.
    public var bytes: Int64? { bytes(in: .current) }

    /// A comma is the decimal mark where the locale has it. Elsewhere "1,500" isn't a size: it must not become 1.5.
    func bytes(in locale: Locale) -> Int64? {
        var text = amount.trimmingCharacters(in: .whitespaces)
        if locale.decimalSeparator == "," { text.replace(",", with: ".") }
        guard !text.isEmpty else { return 0 }
        guard let number = Double(text), number.isFinite, number >= 0 else { return nil }
        let bytes = (number * Double(unit.bytes)).rounded()
        return bytes < Double(Int64.max) ? Int64(bytes) : nil
    }

    /// The units to choose from: those of 1000, and the one the size has now if it is another.
    public var choices: [ByteUnit] { [.mb, .gb, .tb] + (unit.countsIn1024 ? [unit] : []) }

    /// "That is 26.8 GB.", for a size in a unit of 1024.
    public var note: String? {
        guard unit.countsIn1024, let bytes, bytes > 0 else { return nil }
        return "That is \(ByteSize.text(bytes))."
    }

    /// Whether somebody typed something else. The unit of an empty field doesn't count.
    public func differs(from saved: SizeEntry) -> Bool {
        let (mine, theirs) = (amount.trimmingCharacters(in: .whitespaces), saved.amount)
        return mine != theirs || (!mine.isEmpty && unit != saved.unit)
    }
}
