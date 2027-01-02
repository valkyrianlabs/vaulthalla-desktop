public import Foundation
public import VHContract

/// One recorded series, ready to draw.
public struct HealthTrend: Sendable, Hashable, Identifiable {
    public struct Point: Sendable, Hashable {
        public var date: Date
        public var value: Double
        /// The lowest and highest in the point's time, where the server kept them (`health.drilldown`).
        public var range: ClosedRange<Double>?

        public init(date: Date, value: Double, range: ClosedRange<Double>? = nil) {
            self.date = date
            self.value = value
            self.range = range
        }
    }

    /// How many there were from one time to another.
    public struct Bar: Sendable, Hashable {
        public var from: Date
        public var to: Date
        public var value: Double
    }

    public var key: String
    public var label: String
    public var unit: String
    /// In time order.
    public var points: [Point]

    public var id: String { key }

    public init(key: String, label: String, unit: String, points: [Point]) {
        self.key = key
        self.label = label
        self.unit = unit
        self.points = points.sorted { $0.date < $1.date }
    }

    /// Where the server's own label is a shorthand ("Mutations 24h"): the words the charts use.
    static let names = [
        "activity_mutations_24h": "Changes in 24 hours",
        "sync_bytes_24h": "Sent and received in 24 hours",
        "sync_errors_24h": "Failed syncs in 24 hours",
        "sync_failed_ops_24h": "Failed sync operations in 24 hours",
        "retention_trash_bytes": "In the trash",
        "operations_failed_24h": "Failed operations in 24 hours",
    ]

    public init(_ serie: WsModel.StatsTrends.Serie) {
        self.init(key: serie.key, label: Self.names[serie.key] ?? (serie.label.isEmpty ? serie.key : serie.label), unit: serie.unit,
                  points: serie.points.filter(\.value.isFinite).map {
                      var range: ClosedRange<Double>?
                      if let low = $0.min?.wrapped, let high = $0.max?.wrapped, low <= high { range = low...high }
                      return Point(date: Date(timeIntervalSince1970: TimeInterval($0.createdAt)), value: $0.value, range: range)
                  })
    }

    /// From zero, so a quiet line is low and flat instead of filling its box with noise.
    public var domain: ClosedRange<Double> {
        let lowest = min(0, points.map { min($0.value, $0.range?.lowerBound ?? $0.value) }.min() ?? 0)
        let highest = max(0, points.map { max($0.value, $0.range?.upperBound ?? $0.value) }.max() ?? 0)
        return lowest...(highest > lowest ? highest : lowest + 1)
    }

    /// The points in unbroken runs. A silence longer than two and a half times the usual distance between samples ends one:
    /// a sample that is late isn't a gap, one that is missing is.
    public var runs: [[Point]] {
        guard let limit = silence else { return points.isEmpty ? [] : [points] }
        var runs: [[Point]] = []
        for point in points {
            if let last = runs.last?.last, point.date.timeIntervalSince(last.date) <= limit {
                runs[runs.count - 1].append(point)
            } else {
                runs.append([point])
            }
        }
        return runs
    }

    /// How long there may be nothing between two samples of one run; nil with fewer than two.
    private var silence: TimeInterval? {
        let steps = zip(points.dropFirst(), points).map { $0.date.timeIntervalSince($1.date) }.filter { $0 > 0 }.sorted()
        return steps.isEmpty ? nil : steps[(steps.count - 1) / 2] * 2.5
    }

    /// One unbroken line of a chart.
    public struct Stroke: Sendable, Hashable, Identifiable {
        /// No two in a chart share it, whatever series they are of: marks of one id are joined.
        public var id: String
        public var points: [Point]
        /// A sample with silence on both sides: a dot, since no line goes through it.
        public var isDot: Bool { points.count == 1 }
    }

    /// The series as lines to draw: a gap in the data is a gap in the line. What is counted has bars instead.
    public var strokes: [Stroke] {
        isCount ? [] : runs.enumerated().map { Stroke(id: "\(key)|\($0.offset)", points: $0.element) }
    }

    /// The reading nearest to `date`; nil where nothing was recorded around it.
    public func value(at date: Date) -> Double? {
        guard let nearest = points.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }) else { return nil }
        guard let silence else { return nearest.value }
        if runs.contains(where: { $0[0].date <= date && date <= $0[$0.count - 1].date }) { return nearest.value }
        return abs(nearest.date.timeIntervalSince(date)) <= silence / 2 ? nearest.value : nil
    }

    /// The stretches with a range behind the line. None is drawn towards a point without one, or across a gap.
    public var bands: [[Point]] {
        runs.flatMap { run in run.split { $0.range == nil }.map(Array.init) }.filter { $0.count > 1 }
    }

    /// Each point says how many there were in its time, not how things stood: bars, not a line.
    public var isCount: Bool { key == "operations_failed" }

    /// The counts of a window in bars wide enough to see: an hour each in a day, six in a week. A time nobody measured has none.
    public func bars(in window: ClosedRange<Date>) -> [Bar] {
        let length = window.upperBound.timeIntervalSince(window.lowerBound)
        guard isCount, length > 0 else { return [] }
        let width = [1, 2, 3, 6, 12].map { $0 * 3_600.0 }.first { length / $0 <= 30 } ?? 86_400
        // A point stands at the end of its time; the bars end with the window.
        let sums = points.filter { window.contains($0.date) }.reduce(into: [Int: Double]()) { sums, point in
            sums[Int(window.upperBound.timeIntervalSince(point.date) / width), default: 0] += point.value
        }
        return sums.sorted { $0.key > $1.key }.map { back, value in
            let to = window.upperBound.addingTimeInterval(-Double(back) * width)
            return Bar(from: max(to.addingTimeInterval(-width), window.lowerBound), to: to, value: value)
        }
    }
}

/// What the server recorded in the last day (`stats.system.trends`), and which series belongs to what.
public struct DayTrends: Sendable, Hashable {
    public static let hours: Int64 = 24

    public var window: ClosedRange<Date>
    public var series: [String: HealthTrend]

    public init(until: Date, series: [HealthTrend]) {
        window = until.addingTimeInterval(-Double(Self.hours) * 3_600)...until
        self.series = Dictionary(series.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public init(_ stats: WsModel.StatsTrends) {
        self.init(until: Date(timeIntervalSince1970: TimeInterval(stats.checkedAt)), series: stats.series.map(HealthTrend.init))
    }

    /// The time an answer is about, whatever its length.
    public static func window(_ stats: WsModel.StatsTrends) -> ClosedRange<Date> {
        let until = Date(timeIntervalSince1970: TimeInterval(stats.checkedAt))
        return until.addingTimeInterval(-Double(max(stats.windowHours, 1)) * 3_600)...until
    }

    /// A series there is something to draw of: one sample is no trend.
    public func drawable(_ key: String) -> HealthTrend? { series[key].flatMap { $0.points.count > 1 ? $0 : nil } }

    /// A card's metric and the series that recorded the same thing: more than one where a rule may compare another unit of it.
    private static let recorded: [String: [String]] = [
        "system.threadpools|pressure": ["threadpool_pressure"],
        "system.threadpools|queue": ["threadpool_queue_depth"],
        "system.connections|sessions": ["connections_active_ws"],
        "system.connections|unauthenticated": ["connections_unauthenticated"],
        "system.fuse|alertable_error_rate": ["fuse_error_rate"],
        "system.fuse|avg_latency": ["fuse_latency_avg_ms"],
        "system.db|connections": ["db_connection_pressure", "db_connections_total"],
        "system.db|oldest_tx": ["db_oldest_transaction_age_seconds"],
        "system.db|cache_hit": ["db_cache_hit_ratio"],
        "system.retention|overdue": ["retention_trash_overdue_count"],
        "system.retention|sync_backlog": ["retention_sync_backlog"],
        "system.retention|audit_backlog": ["retention_audit_backlog"],
        "system.retention|cache_expired": ["retention_cache_expired"],
        "system.operations|pending": ["operations_pending"],
        "system.operations|in_progress": ["operations_in_progress"],
        "system.operations|stalled": ["operations_stalled"],
        // When they failed, where the server recorded it, rather than how many a rolling day had.
        "system.operations|failed_24h": ["operations_failed", "operations_failed_24h"],
    ]

    /// The series behind a finding's metric; `unit` prefers the one a rule's threshold can be drawn on.
    public func trend(cardID: String, metricKey: String?, unit: String? = nil) -> HealthTrend? {
        guard let metricKey else { return nil }
        let found = (Self.recorded["\(cardID)|\(metricKey)"] ?? []).compactMap(drawable)
        return found.first { $0.unit == unit } ?? found.first
    }

    /// The chart of a finding: the first value of its rule that was recorded, with the limit when both are in one unit.
    public func chart(of finding: HealthFindings.Finding) -> (trend: HealthTrend, limit: FindingWhy.Evidence?)? {
        for evidence in finding.why.evidence {
            guard let trend = trend(cardID: finding.cardID, metricKey: evidence.metricKey, unit: evidence.unit) else { continue }
            // A limit on a whole day says nothing about an hour's bar.
            let drawable = !trend.isCount && evidence.unit == trend.unit && FindingWords.limit(evidence) != nil
            return (trend, drawable ? evidence : nil)
        }
        return trend(cardID: finding.cardID, metricKey: finding.metricKey).map { ($0, nil) }
    }
}

/// Where a chart's pointer comes to rest: on what was recorded, never between two samples.
extension HealthTrend {
    /// The sample `date` belongs to, or the middle of its bar; nil where nothing was recorded around it.
    public func sample(at date: Date, in window: ClosedRange<Date>) -> Date? {
        if isCount { return bars(in: window).first { $0.from < date && date <= $0.to }.map { $0.from.addingTimeInterval($0.to.timeIntervalSince($0.from) / 2) } }
        guard value(at: date) != nil else { return nil }
        return points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }?.date
    }

    /// The nearest sample of any of a chart's series.
    public static func sample(at date: Date, of series: [HealthTrend], in window: ClosedRange<Date>) -> Date? {
        series.compactMap { $0.sample(at: date, in: window) }.min { abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date)) }
    }
}

/// When the trackpad answers a pointer that goes from sample to sample: at each, but never so often that it hums.
public struct SampleDetents: Sendable, Equatable {
    /// The least time between two.
    public static let rest: Duration = .milliseconds(50)

    private var sample: Date?
    private var answered: Duration?

    public init() {}

    /// The pointer is at `sample` now, or at none. True: this is one to feel. `now`: on any clock that only goes forward.
    public mutating func move(to sample: Date?, now: Duration) -> Bool {
        defer { self.sample = sample }
        // Coming into the chart is no step from one to another.
        guard let sample, let last = self.sample, last != sample else { return false }
        if let answered, now - answered < Self.rest { return false }
        answered = now
        return true
    }
}
