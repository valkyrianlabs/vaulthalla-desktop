import Charts
import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The web console's Health → Activity: the operation queue with recent failures, then trends from the stats
/// snapshots, charted by unit with a value readout under the pointer.
struct ActivityHealthPage: View {
    var queries: NodeQueries
    var reading: HealthReading

    @State private var windowHours: Int64 = 168

    var body: some View {
        let operations = queries.query(Ws.Stats.System.Operations.self)
        let trends = queries.query(Ws.Stats.System.Trends.self, .init(windowHours: windowHours))
        VStack(alignment: .leading, spacing: Theme.stackSpacing) {
            HealthLead(reading: reading, checks: [.operations], figures: [
                .init(label: "Running", value: reading.card("system.operations")?.metric("in_progress")?.display,
                      trendKey: "operations_in_progress"),
                .init(label: "Waiting", value: reading.card("system.operations")?.metric("pending")?.display,
                      trendKey: "operations_pending"),
                .init(label: "Failed in 24 hours", value: reading.card("system.operations")?.metric("failed_24h")?.display,
                      trendKey: "operations_failed_24h"),
                .init(label: "Stuck", value: reading.card("system.operations")?.metric("stalled")?.display,
                      trendKey: "operations_stalled"),
            ])
            .padding(.bottom, 8)
            HealthDetailSection(anchor: .operationQueue, title: "Queue and recent failures", reading: reading,
                                query: operations, subject: "operations", summary: { $0.stats.map(Self.describe) }) { response in
                if let stats = response.stats {
                    OperationsBody(stats: stats, reading: reading)
                } else {
                    Text("The daemon has no operation statistics yet.").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
            }
            HealthDetailSection(anchor: .trends, title: "Trends", reading: reading, query: trends, subject: "trends",
                                startsOpen: true, summary: { $0.stats.map(Self.describe) }) {
                TrendWindowPicker(hours: $windowHours)
            } content: { response in
                TrendsBody(stats: response.stats)
            }
        }
        .observing(operations, polling: HealthPolling.detail)
        .observing(trends, polling: HealthPolling.trends)
    }

    private static func describe(_ stats: WsModel.OperationStats) -> String {
        let failures = stats.recentOperationErrors.count
        let latest = stats.recentOperationErrors.compactMap(\.occurredAt).max()
        guard failures > 0 else { return "No recent failure" }
        return "\(failures) recent failure\(failures == 1 ? "" : "s")" + (latest.map { ", the last \(Format.relative(epoch: $0))" } ?? "")
    }

    private static func describe(_ stats: WsModel.StatsTrends) -> String {
        "\(stats.series.count) figures over \(TrendWindowPicker.words(stats.windowHours))"
    }
}

// MARK: - Operations

private struct OperationsBody: View {
    var stats: WsModel.OperationStats
    var reading: HealthReading

    @Environment(AppModel.self) private var model
    @Environment(\.failuresShown) private var failuresShown
    @State private var sort: DataSort? = DataSort(column: "when", ascending: false)
    @State private var selection: String?

    var body: some View {
        let focus = model.healthTarget(on: .operationQueue)
        let rows = Array(stats.recentOperationErrors.enumerated()).map { FailureRow(index: $0, error: $1) }
        let tone = StatusTone(severity: stats.overallStatus)
        VStack(alignment: .leading, spacing: 20) {
            StatGrid(minimum: 180, uniformHeight: true) {
                StatTile(label: "Queued", value: Format.count(stats.pendingOperations),
                         hint: stats.oldestPendingOperationAgeSeconds.map { "oldest \(FindingWords.duration($0))" })
                StatTile(label: "In progress", value: Format.count(stats.inProgressOperations),
                         hint: stats.oldestInProgressOperationAgeSeconds.map { "oldest \(FindingWords.duration($0))" })
                StatTile(label: "Stalled", value: Format.count(stats.stalledOperations),
                         hint: "no progress for \(FindingWords.duration(stats.staleThresholdSeconds))",
                         tone: stats.stalledOperations > 0 && (tone == .warn || tone == .danger) ? tone : nil,
                         highlighted: focus?.metricKey == "stalled" || focus?.code == "system.operations.stalled")
                StatTile(label: "Failed (24 h)", value: Format.count(stats.failedOperations24h),
                         tone: stats.failedOperations24h > 0 && (tone == .warn || tone == .danger) ? tone : nil,
                         highlighted: focus?.code == "system.operations.failed_recent")
                StatTile(label: "Cancelled (24 h)", value: Format.count(stats.cancelledOperations24h))
                StatTile(label: "Share uploads", value: Format.count(stats.activeShareUploads),
                         hint: "\(Format.count(stats.stalledShareUploads)) stalled · "
                            + "\(Format.count(stats.failedShareUploads24h)) failed (24 h)")
            }

            AdaptiveColumns(minColumnWidth: 220, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    SubHeading("By status")
                    BarList(items: Self.bars(stats.operationsByStatus), empty: "No operations recorded.")
                }
                VStack(alignment: .leading, spacing: 8) {
                    SubHeading("By type")
                    BarList(items: Self.bars(stats.operationsByType), empty: "No operations recorded.")
                }
                VStack(alignment: .leading, spacing: 8) {
                    SubHeading("Active share uploads")
                    if stats.uploadBytesExpectedActive > 0 {
                        ProgressView(value: Double(stats.uploadBytesReceivedActive),
                                     total: Double(stats.uploadBytesExpectedActive))
                            .tint(.accentFill)
                        Text("\(Format.bytes(stats.uploadBytesReceivedActive)) of "
                             + "\(Format.bytes(stats.uploadBytesExpectedActive))"
                             + (stats.oldestActiveUploadAgeSeconds.map { " · oldest \(FindingWords.duration($0))" } ?? ""))
                            .font(.secondaryText).monospacedDigit().foregroundStyle(.fgMuted)
                    } else {
                        Text(stats.activeShareUploads == 0 ? "No share uploads in flight." : "Upload progress isn't reported.")
                            .font(.secondaryText).foregroundStyle(.fgSubtle)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SubHeading("Recent failures")
                if let operation = focus?.operation {
                    OpenedFailure(operation: operation, rows: rows, reading: reading)
                        #if DEBUG
                        // For tools/ui/sweep.sh: whether the page really went there.
                        .onScrollVisibilityChange(threshold: 0.9) { print("VHDebugShown failure=\($0)") }
                        #endif
                }
                DataTable(rows: rows, id: \.id, columns: Self.columns, sort: $sort, selection: $selection,
                          tone: { StatusTone(severity: $0.error.status) == .danger ? .danger : nil },
                          help: \.description, copyText: \.description,
                          empty: "No failed or cancelled operations recently.")
            }
            .id(FailuresAnchor.failures)
        }
        // Led here from a finding: that operation is the selected one, and in view.
        .task(id: focus?.id) {
            guard let operation = focus?.operation else { return }
            selection = FailureRow.id(operation)
            failuresShown.wrappedValue = focus?.id
        }
    }

    private static func bars(_ counts: [String: Int64]) -> [BarItem] {
        counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map { key, value in
            BarItem(id: key, label: Format.words(key), value: Double(value), display: Format.count(value))
        }
    }

    @MainActor private static let columns: [DataColumn<FailureRow>] = [
        DataColumn("when", "When", width: .flexible(min: 90, weight: 0.8),
                   sortKey: { .number($0.error.occurredAt.map(Double.init)) }) { row in
            Text(row.error.occurredAt.map { Format.relative(epoch: $0) } ?? "—")
                .monospacedDigit().foregroundStyle(.fgSubtle)
        },
        DataColumn("op", "Operation", width: .flexible(min: 90, weight: 0.8), sortKey: { .text($0.error.operation) }) { row in
            Text(Format.words(row.error.operation)).foregroundStyle(.fg)
        },
        DataColumn("status", "Status", width: .flexible(min: 90, weight: 0.7), sortKey: { .text($0.error.status) }) { row in
            HStack(spacing: 6) {
                StatusSymbol(tone: StatusTone(severity: row.error.status))
                Text(Format.words(row.error.status)).foregroundStyle(.fgMuted)
            }
        },
        DataColumn("path", "Path", width: .flexible(min: 160, weight: 1.6), hideBelow: 620,
                   sortKey: { .text($0.error.path.isEmpty ? $0.error.target : $0.error.path) }) { row in
            // AnyView: `truncationMode`'s opaque result can't cross into the column's main-actor cell otherwise.
            AnyView(Text(row.error.path.isEmpty ? (row.error.target.isEmpty ? "—" : row.error.target) : row.error.path)
                .fontDesign(.monospaced).font(.secondaryText).truncationMode(.middle).foregroundStyle(.fgMuted))
        },
        DataColumn("error", "Error", width: .flexible(min: 140, weight: 1.6), hideBelow: 480) { row in
            Text(row.error.error ?? "—").foregroundStyle(.fgMuted)
        },
    ]
}

/// Where a failed operation a finding leads to is shown.
enum FailuresAnchor { case failures }

extension EnvironmentValues {
    /// The link whose failed operation the page shows, for the page to scroll there.
    @Entry var failuresShown: Binding<UUID?> = .constant(nil)
}

private struct FailureRow: Identifiable {
    var index: Int
    var error: WsModel.OperationStats.RecentOperationError

    /// An older server doesn't say which row it is.
    var id: String { error.id.map { Self.id(OperationReference(source: error.source, id: $0)) } ?? "#\(index)" }

    static func id(_ operation: OperationReference) -> String { "\(operation.source)|\(operation.id)" }

    var description: String {
        var parts = ["\(Format.words(error.operation)) \(error.status)"]
        if let at = error.occurredAt {
            parts.append(Date(timeIntervalSince1970: TimeInterval(at)).formatted(date: .abbreviated, time: .standard))
        }
        if !error.path.isEmpty { parts.append(error.path) } else if !error.target.isEmpty { parts.append(error.target) }
        if let message = error.error { parts.append(message) }
        return parts.joined(separator: "\n")
    }
}

/// The failure a finding led to, whole. The finding counts a day and the list has only the latest, so it may not be among
/// them: then there is what the finding itself says.
private struct OpenedFailure: View {
    var operation: OperationReference
    var rows: [FailureRow]
    var reading: HealthReading

    var body: some View {
        let listed = rows.first { $0.id == FailureRow.id(operation) }?.error
        let subject = reading.findings?.findings.lazy.flatMap(\.why.subjects).first { $0.operation == operation }
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StatusSymbol(tone: StatusTone(severity: listed?.status ?? "failed"))
                Text(Format.words(listed?.operation ?? subject?.name ?? "Operation")).fontWeight(.medium).foregroundStyle(.fg)
                Text(Format.words(listed?.status ?? "failed")).foregroundStyle(.fgMuted)
                Spacer(minLength: 0)
                if let at = listed?.occurredAt.map({ Date(timeIntervalSince1970: TimeInterval($0)) }) ?? subject?.at {
                    Text(FindingWords.moment(at)).foregroundStyle(.fgSubtle).monospacedDigit()
                }
            }
            if let place = listed.map({ $0.path.isEmpty ? $0.target : $0.path }), !place.isEmpty {
                Text(place).font(.secondaryCode).foregroundStyle(.fgMuted)
            }
            if let error = listed?.error ?? subject?.detail { Text(error).foregroundStyle(.fg) }
            if listed == nil {
                Text(subject == nil ? "The failure you opened is no longer among the latest ones."
                    : "The failure you opened is older than the list below, so its path isn’t shown.")
                    .foregroundStyle(.fgSubtle)
            }
        }
        .font(.secondaryText)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.selection, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
    }
}

// MARK: - Trends

/// The times trends can be seen over, of a server and of a vault alike: the console's.
struct TrendWindowPicker: View {
    @Binding var hours: Int64

    static let hours: [Int64] = [24, 168, 720]

    /// "24 hours", "7 days"
    static func words(_ hours: Int64) -> String { hours > 24 ? "\(hours / 24) days" : "\(hours) hours" }

    var body: some View {
        Picker("Window", selection: $hours) {
            ForEach(Self.hours, id: \.self) { Text($0 == 24 ? "24 h" : Self.words($0)).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .controlSize(.small)
    }
}

/// The range a figure moved in behind its line, where the server kept it.
struct TrendBand: ChartContent {
    var trend: HealthTrend
    var color: Color
    /// As the line it is behind.
    var isSmooth: Bool

    var body: some ChartContent {
        ForEach(Array((trend.isCount ? [] : trend.bands).enumerated()), id: \.offset) { index, band in
            ForEach(band, id: \.date) { point in
                if let range = point.range {
                    AreaMark(x: .value("Time", point.date), yStart: .value("Lowest", range.lowerBound),
                             yEnd: .value("Highest", range.upperBound), series: .value("Range", "\(trend.key) \(index)"))
                        .foregroundStyle(color.opacity(0.16))
                        .interpolationMethod(isSmooth ? .monotone : .linear)
                }
            }
        }
    }
}

/// How many there were, a bar for each stretch of time.
struct TrendBars: ChartContent {
    var bars: [HealthTrend.Bar]
    var color: Color
    var selected: Date?

    var body: some ChartContent {
        ForEach(bars, id: \.from) { bar in
            let gap = bar.to.timeIntervalSince(bar.from) * 0.1
            RectangleMark(xStart: .value("From", bar.from.addingTimeInterval(gap)), xEnd: .value("To", bar.to.addingTimeInterval(-gap)),
                          yStart: .value("None", 0), yEnd: .value("Count", bar.value))
                .foregroundStyle(color.opacity(selected.map { bar.from < $0 && $0 <= bar.to } ?? true ? 0.9 : 0.5))
                .cornerRadius(1.5)
        }
    }
}

extension HealthTrend {
    /// The series named by `keys` that share the first one's unit, in that order.
    static func pick(_ keys: [String], from stats: WsModel.StatsTrends) -> [HealthTrend] {
        let found = keys.compactMap { key in stats.series.first { $0.key == key }.map { HealthTrend($0) } }
        guard let unit = found.first?.unit else { return [] }
        return found.filter { $0.unit == unit && !$0.points.isEmpty }
    }

    /// A value in the series' unit: "2.1%", "1.2 MB", "0.4 ms", "18 ops/s".
    static func format(_ value: Double, unit: String) -> String {
        switch unit {
        case "ratio": Format.percent(value)
        case "bytes": Format.bytes(Int64(value.rounded()))
        case "bytes/s", "bytes_per_second": Format.bytes(Int64(value.rounded())) + "/s"
        case "ms": Format.milliseconds(value)
        case "seconds", "s": FindingWords.duration(Int64(value.rounded()))
        case "count", "": value.formatted(.number.precision(.fractionLength(0...1)))
        default: value.formatted(.number.precision(.fractionLength(0...2))) + " " + unit
        }
    }
}

/// Lines over time with axes and a pointer readout: hover the chart to read every series at that moment. A series that counts
/// has bars instead and is charted by itself.
struct TrendChart: View {
    var series: [HealthTrend]
    /// What the bars divide; without it, the time there are points for.
    var window: ClosedRange<Date>?
    var height: CGFloat = 150
    /// Off where the title above already says what the one line is.
    var isNamed = true

    @State private var selected: Date?

    var body: some View {
        let unit = series.first?.unit ?? ""
        let bars = bars
        VStack(alignment: .leading, spacing: 6) {
            // The moment under the pointer keeps its place while there is none, so pointing never moves the chart.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    legend(bars, unit: unit)
                    Spacer(minLength: 0)
                    moment
                }
                VStack(alignment: .leading, spacing: 2) {
                    FlowLayout(spacing: 12) { legend(bars, unit: unit) }
                    moment
                }
            }
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)

            Chart {
                TrendBars(bars: bars, color: color(0), selected: selected)
                // One or two of them get whole numbers beside them.
                if !bars.isEmpty || isZero { RuleMark(y: .value("Count", 2)).opacity(0) }
                ForEach(Array(series.enumerated()), id: \.element.key) { index, serie in
                    TrendBand(trend: serie, color: color(index), isSmooth: true)
                }
                ForEach(Array(series.enumerated()), id: \.element.key) { index, serie in
                    ForEach(serie.isCount ? [] : serie.points, id: \.date) { point in
                        LineMark(x: .value("Time", point.date), y: .value(serie.label, point.value),
                                 series: .value("Series", serie.key))
                            .foregroundStyle(color(index))
                            .lineStyle(StrokeStyle(lineWidth: 1.6))
                            .interpolationMethod(.monotone)
                    }
                }
                if let selected {
                    RuleMark(x: .value("Selected", selected))
                        .foregroundStyle(Color.lineStrong)
                        .lineStyle(StrokeStyle(lineWidth: 1))
                }
            }
            .chartXSelection(value: $selected)
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(Color.line)
                    AxisValueLabel {
                        if let number = value.as(Double.self) {
                            Text(HealthTrend.format(number, unit: unit)).foregroundStyle(Color.fgSubtle)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                    AxisGridLine().foregroundStyle(Color.line.opacity(0.5))
                    // On a narrow card a date gives way to the one before it.
                    if isDay {
                        AxisValueLabel(format: .dateTime.hour(), collisionResolution: .greedy(minimumSpacing: 8)).foregroundStyle(Color.fgSubtle)
                    } else {
                        AxisValueLabel(collisionResolution: .greedy(minimumSpacing: 8)).foregroundStyle(Color.fgSubtle)
                    }
                }
            }
            .frame(height: height)
            .accessibilityLabel(series.map(\.label).joined(separator: ", "))
        }
    }

    private func legend(_ bars: [HealthTrend.Bar], unit: String) -> some View {
        ForEach(Array(series.enumerated()), id: \.element.key) { index, serie in
            HStack(spacing: 5) {
                Capsule().fill(color(index)).frame(width: 12, height: 3)
                if isNamed { Text(serie.label).lineLimit(1) }
                if let value = serie.isCount ? count(bars, at: selected) : value(of: serie, at: selected) ?? serie.points.last?.value {
                    Text(HealthTrend.format(value, unit: unit))
                        .monospacedDigit()
                        .foregroundStyle(.fg)
                }
            }
        }
    }

    private var moment: some View {
        Text((selected ?? .now).formatted(date: .abbreviated, time: .shortened))
            .monospacedDigit()
            .lineLimit(1)
            .opacity(selected == nil ? 0 : 1)
            .accessibilityHidden(selected == nil)
    }

    /// Within a day the hour says enough.
    private var isDay: Bool { window.map { $0.upperBound.timeIntervalSince($0.lowerBound) <= 86_400 } ?? false }

    /// Nothing but zeros: the line lies on the ground then, not in the middle of an empty scale.
    private var isZero: Bool { series.allSatisfy { $0.points.allSatisfy { $0.value == 0 } } }

    private var bars: [HealthTrend.Bar] {
        guard let serie = series.first, serie.isCount, let first = serie.points.first?.date, let last = serie.points.last?.date else { return [] }
        return serie.bars(in: window ?? first...last)
    }

    /// How many in the bar under the pointer, or in all.
    private func count(_ bars: [HealthTrend.Bar], at date: Date?) -> Double {
        guard let date else { return bars.reduce(0) { $0 + $1.value } }
        return bars.first { $0.from < date && date <= $0.to }?.value ?? 0
    }

    private func color(_ index: Int) -> Color {
        Color.series[index % Color.series.count]
    }

    /// The series' value nearest to `date`.
    private func value(of serie: HealthTrend, at date: Date?) -> Double? {
        guard let date else { return nil }
        return serie.points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }?.value
    }
}

/// Curated charts, each grouping series that share a unit (the web console's list).
enum TrendCharts {
    static let charts: [(title: String, keys: [String])] = [
        ("Operation queue", ["operations_pending", "operations_in_progress", "operations_stalled"]),
        ("Failed operations", ["operations_failed"]),
        // Of a server that doesn't say when they failed.
        ("Failed operations (24 h)", ["operations_failed_24h"]),
        ("Thread pool pressure", ["threadpool_pressure"]),
        ("Thread pool queue depth", ["threadpool_queue_depth"]),
        ("FUSE operations", ["fuse_ops_per_second"]),
        ("FUSE error rate", ["fuse_error_rate", "fuse_expected_error_rate", "fuse_raw_error_rate"]),
        ("FUSE latency", ["fuse_latency_avg_ms"]),
        ("FUSE throughput", ["fuse_read_bytes_per_second", "fuse_write_bytes_per_second"]),
        ("Cache hit rate", ["fs_cache_hit_rate", "db_cache_hit_ratio"]),
        ("Cache usage", ["fs_cache_used_bytes", "http_cache_used_bytes"]),
        ("Database size", ["db_size_bytes"]),
        ("Database connections", ["db_connections_total", "db_connections_active"]),
        ("Sessions", ["connections_active_ws", "connections_human", "connections_unauthenticated"]),
        ("Cleanup backlog", ["retention_trash_overdue_count", "retention_sync_backlog", "retention_audit_backlog"]),
    ]

    /// The charts the server recorded something for.
    static func recorded(in stats: WsModel.StatsTrends) -> [(title: String, series: [HealthTrend])] {
        let counts = stats.series.contains { $0.key == "operations_failed" }
        return charts.filter { !counts || $0.keys != ["operations_failed_24h"] }
            .map { ($0.title, HealthTrend.pick($0.keys, from: stats)) }.filter { !$0.series.isEmpty }
    }
}

/// The charts; any other series is one pick away.
private struct TrendsBody: View {
    var stats: WsModel.StatsTrends?

    @Environment(AppModel.self) private var model
    @State private var extra: String?

    var body: some View {
        if let stats, !stats.series.isEmpty {
            let window = DayTrends.window(stats)
            let charts = TrendCharts.recorded(in: stats)
            let focus = model.healthTarget(on: .trends)
            VStack(alignment: .leading, spacing: 14) {
                FillingGrid(minimum: 380, spacing: 12) {
                    ForEach(charts, id: \.title) { title, series in
                        ChartCard(title: title, series: series, window: window)
                            .landsHere(series.contains { $0.key == focus?.metricKey } ? focus?.id : nil)
                    }
                }
                HStack(spacing: 12) {
                    Picker("Any series", selection: $extra) {
                        Text("Choose a series…").tag(String?.none)
                        ForEach(stats.series.sorted { $0.label < $1.label }, id: \.key) { serie in
                            Text(serie.label).tag(Optional(serie.key))
                        }
                    }
                    .frame(maxWidth: 360)
                    Text("\(stats.series.count) series recorded in this window")
                        .font(.secondaryText).monospacedDigit().foregroundStyle(.fgSubtle)
                }
                if let extra, let serie = stats.series.first(where: { $0.key == extra }) {
                    ChartCard(title: serie.label, series: [HealthTrend(serie)], window: window)
                        .landsHere(extra == focus?.metricKey ? focus?.id : nil)
                }
            }
            // Led here for a series that has no chart of its own: it is picked.
            .onChange(of: focus?.id, initial: true) {
                guard let key = focus?.metricKey, !charts.contains(where: { $0.series.contains { $0.key == key } }),
                      stats.series.contains(where: { $0.key == key }) else { return }
                extra = key
            }
        } else {
            Text("No snapshots in this window yet. The daemon records one every few minutes while stats snapshots are on.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .frame(maxWidth: .infinity, minHeight: 80)
        }
    }
}

/// One chart with its name.
struct ChartCard: View {
    var title: String
    var series: [HealthTrend]
    var window: ClosedRange<Date>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.bodyText.weight(.semibold)).foregroundStyle(.fg)
            TrendChart(series: series, window: window, height: 140, isNamed: series.count > 1)
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous).strokeBorder(.line, lineWidth: 1)
        }
    }
}
