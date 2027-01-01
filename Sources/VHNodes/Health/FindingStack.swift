public import Foundation

/// How a server's findings are laid out: what needs attention (worst first), the silenced apart, and the ones that just
/// cleared, which stay in their place for a moment. Nothing is dropped: what isn't shown is counted.
public struct FindingStack: Sendable, Hashable {
    /// How many stand open before the rest is behind a count.
    public static let shown = 3

    /// Every finding that isn't silenced, worst first, within a severity the ones nobody saw yet.
    public var attention: [HealthFindings.Finding]
    /// Raised now, but silenced.
    public var silenced: [HealthFindings.Finding]
    /// Silences of classes that aren't raised now.
    public var silences: [HealthFindings.Mark]

    public init(_ findings: HealthFindings) {
        func order(_ finding: HealthFindings.Finding) -> [Int] {
            [finding.healthState.order, finding.state == .active ? 0 : 1]
        }
        attention = findings.findings.enumerated()
            .filter { $0.element.state != .silenced }
            .sorted { (order($0.element) + [$0.offset]).lexicographicallyPrecedes(order($1.element) + [$1.offset]) }
            .map(\.element)
        silenced = findings.findings.filter { $0.state == .silenced }
        silences = findings.silences
    }

    public var silencedCount: Int { silenced.count + silences.count }

    // MARK: Cleared

    /// One that was in the list and isn't raised any more.
    public struct Cleared: Sendable, Hashable, Identifiable {
        public var finding: HealthFindings.Finding
        /// Where it stood, so it clears in its place.
        public var index: Int
        public var at: Date

        public var id: String { finding.id }

        public init(finding: HealthFindings.Finding, index: Int, at: Date) {
            self.finding = finding
            self.index = index
            self.at = at
        }

        /// "Resolved at 10:31 AM. It was open for 6 h."
        public func sentence(now: Date = .now) -> String {
            let when = "Resolved at \(FindingWords.moment(at, now: now))."
            guard let opened = finding.why.openedAt, at.timeIntervalSince(opened) >= 60 else { return when }
            return "\(when) It was open for \(FindingWords.duration(Int64(at.timeIntervalSince(opened))))."
        }
    }

    /// What `before` listed and `now` doesn't raise any more. Silencing one doesn't resolve it.
    public static func cleared(from before: [HealthFindings.Finding], now findings: HealthFindings) -> [Cleared] {
        let raised = Set(findings.findings.map(\.id))
        return before.enumerated().filter { !raised.contains($0.element.id) }
            .map { Cleared(finding: $0.element, index: $0.offset, at: findings.checkedAt) }
    }

    public struct Entry: Sendable, Hashable, Identifiable {
        public var finding: HealthFindings.Finding
        public var cleared: Cleared?
        public var id: String { finding.id }
    }

    /// What stands open and what is behind the count, with `cleared` in their places. A cleared one never pushes an open
    /// one behind the count, and one that came back is raised again, not resolved.
    public func entries(cleared: [Cleared], all: Bool = false) -> (shown: [Entry], folded: Int) {
        let open = all ? attention : Array(attention.prefix(Self.shown))
        var entries = open.map { Entry(finding: $0, cleared: nil) }
        let raised = Set(attention.map(\.id))
        for one in cleared.sorted(by: { $0.index < $1.index }) where !raised.contains(one.id) {
            entries.insert(Entry(finding: one.finding, cleared: one), at: min(one.index, entries.count))
        }
        return (entries, attention.count - open.count)
    }
}
