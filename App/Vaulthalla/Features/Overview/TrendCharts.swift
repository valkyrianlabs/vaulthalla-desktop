import AppKit
import Charts
import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The server's recorded trends over a day, a week or a month, and below them what happened meanwhile. The Activity page has them
/// all, the Database page its own.
struct ServerTrendsSection: View {
    var queries: NodeQueries
    var reading: HealthReading
    /// The series to chart; nil for all of them and any other.
    var only: Set<String>?

    @State private var windowHours: Int64 = 168
    /// When somebody looked: the events are asked for once per window, never polled.
    @State private var asked = Date.now
    @State private var crosshair = TrendCrosshair()

    #if DEBUG
    private static let debugHours = Int64(UserDefaults.standard.integer(forKey: "VHDebugTrendHours"))
    #endif

    var body: some View {
        let trends = queries.query(Ws.Stats.System.Trends.self, .init(windowHours: windowHours))
        let happened = queries.tellsHealthEvents
            ? queries.query(Ws.Health.Events.List.self, TrendEvents.request(hours: windowHours, asked: asked)) : nil
        HealthDetailSection(anchor: .trends, title: "Trends", reading: reading, query: trends, subject: "trends",
                            startsOpen: true, showsState: false, summary: { $0.stats.map(describe) }) {
            TrendWindowPicker(hours: $windowHours)
        } content: { response in
            TrendsBody(stats: response.stats, happened: happened?.value, only: only)
        }
        .environment(\.trendCrosshair, crosshair)
        .observing(trends, polling: HealthPolling.trends)
        .task(id: happened.map(ObjectIdentifier.init)) { await happened?.observe() }
        #if DEBUG
        .onAppear { if Self.debugHours > 0 { windowHours = Self.debugHours } }
        // `-VHDebugCrosshair 0.4`: as if the pointer stood that far along every chart.
        .onChange(of: trends.value?.stats?.checkedAt, initial: true) {
            let place = UserDefaults.standard.double(forKey: "VHDebugCrosshair")
            guard place > 0, let window = trends.value?.stats.map(DayTrends.window) else { return }
            crosshair.mark(window.lowerBound.addingTimeInterval(place * window.upperBound.timeIntervalSince(window.lowerBound)), isExact: false)
        }
        #endif
    }

    private func describe(_ stats: WsModel.StatsTrends) -> String {
        let count = only.map { only in stats.series.filter { only.contains($0.key) }.count } ?? stats.series.count
        return "\(count) figures over \(TrendWindowPicker.words(stats.windowHours))"
    }
}

/// Where the pointer stands in time, for every chart of a page: pointing at one reads them all.
@Observable
final class TrendCrosshair {
    private(set) var date: Date?
    /// A time of its own, such as an event's: charts mark it where it is and not at their nearest sample.
    private(set) var isExact = false
    @ObservationIgnored private var detents = SampleDetents()
    @ObservationIgnored private let start = ContinuousClock.now

    /// The pointer over a chart: it snaps to the chart's samples, and the trackpad says so.
    func point(at date: Date?, of series: [HealthTrend], in window: ClosedRange<Date>) {
        let sample = date.flatMap { HealthTrend.sample(at: $0, of: series, in: window) }
        if detents.move(to: sample, now: .now - start) {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .drawCompleted)
        }
        mark(sample ?? date, isExact: false)
    }

    func mark(_ date: Date?, isExact: Bool = true) {
        if self.isExact != isExact { self.isExact = isExact }
        if self.date != date { self.date = date }
    }

    /// Where it stands in a chart, whose samples may be others than those of the one under the pointer.
    func place(of series: [HealthTrend], in window: ClosedRange<Date>) -> Date? {
        guard let date, !isExact else { return date }
        return HealthTrend.sample(at: date, of: series, in: window) ?? date
    }
}

/// The crosshair's line, which goes to the next sample in 80 ms. `x`: from the left of the plot.
struct CrosshairRule: View {
    var x: CGFloat

    var body: some View {
        Rectangle()
            .fill(Color.lineStrong)
            .frame(width: 1)
            .offset(x: x - 0.5)
            .animation(Motion.move(.instant), value: x)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    /// nil: each chart has its own.
    @Entry var trendCrosshair: TrendCrosshair?
}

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
/// has bars instead and is charted by itself. Where nothing was recorded there is no line. Along the foot stands what happened.
struct TrendChart: View {
    var series: [HealthTrend]
    /// What happened meanwhile.
    var moments: [HealthMoment] = []
    /// What the bars divide and the whole chart is as long as; without it, the time there are points for.
    var window: ClosedRange<Date>?
    var height: CGFloat = 150
    /// Off where the title above already says what the one line is.
    var isNamed = true

    @Environment(\.trendCrosshair) private var shared
    @State private var own = TrendCrosshair()

    private var crosshair: TrendCrosshair { shared ?? own }

    private var selected: Date? { crosshair.place(of: series, in: span) }

    private var pointing: Binding<Date?> {
        Binding(get: { crosshair.date }, set: { crosshair.point(at: $0, of: series, in: span) })
    }

    var body: some View {
        let unit = series.first?.unit ?? ""
        let bars = bars
        let selected = selected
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
                    ForEach(serie.strokes) { stroke in
                        ForEach(stroke.points, id: \.date) { point in
                            if stroke.isDot {
                                PointMark(x: .value("Time", point.date), y: .value(serie.label, point.value))
                                    .foregroundStyle(color(index))
                                    .symbolSize(9)
                            } else {
                                LineMark(x: .value("Time", point.date), y: .value(serie.label, point.value),
                                         series: .value("Series", stroke.id))
                                    .foregroundStyle(color(index))
                                    .lineStyle(StrokeStyle(lineWidth: 1.6))
                                    .interpolationMethod(.monotone)
                            }
                        }
                    }
                }
            }
            .chartXScale(domain: span)
            // What happened has the foot of the chart to itself.
            .chartYScale(range: .plotDimension(startPadding: moments.isEmpty ? 0 : MomentLane.height))
            .chartXSelection(value: pointing)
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
            .chartOverlay { chart in
                GeometryReader { space in
                    if let plot = chart.plotFrame.map({ space[$0] }) {
                        if let selected, let x = chart.position(forX: selected) {
                            CrosshairRule(x: x).frame(height: plot.height).offset(x: plot.minX, y: plot.minY)
                        }
                        if !moments.isEmpty {
                            MomentLane(moments: moments) { span.contains($0) ? chart.position(forX: $0) : nil }
                                .frame(width: plot.width, height: MomentLane.height)
                                .offset(x: plot.minX, y: plot.maxY - MomentLane.height)
                        }
                    }
                }
            }
            .frame(height: moments.isEmpty ? height : height + MomentLane.height)
            .accessibilityLabel(series.map(\.label).joined(separator: ", "))
        }
    }

    private func legend(_ bars: [HealthTrend.Bar], unit: String) -> some View {
        ForEach(Array(series.enumerated()), id: \.element.key) { index, serie in
            HStack(spacing: 5) {
                Capsule().fill(color(index)).frame(width: 12, height: 3)
                if isNamed { Text(serie.label).lineLimit(1) }
                if let value = serie.isCount ? count(bars, at: selected) : selected.map(serie.value(at:)) ?? serie.points.last?.value {
                    Text(HealthTrend.format(value, unit: unit))
                        .monospacedDigit()
                        .foregroundStyle(.fg)
                }
            }
        }
    }

    private var moment: some View {
        // What stands in the lane there is named with it.
        Text(([(selected ?? .now).formatted(date: .abbreviated, time: .shortened)]
            + [selected.flatMap { TrendEvents.moment(at: $0, of: moments, in: span, around: around)?.title }].compactMap(\.self)).joined(separator: " · "))
            .monospacedDigit()
            .lineLimit(1)
            .opacity(selected == nil ? 0 : 1)
            .accessibilityHidden(selected == nil)
    }

    /// Half a bar, where there are bars: what happened in its time belongs to it.
    private var around: TimeInterval { bars.first.map { $0.to.timeIntervalSince($0.from) / 2 } ?? 0 }

    private var span: ClosedRange<Date> {
        if let window { return window }
        let dates = series.flatMap { [$0.points.first?.date, $0.points.last?.date] }.compactMap(\.self)
        let (first, last) = (dates.min() ?? .now, dates.max() ?? .now)
        return first...max(last, first.addingTimeInterval(60))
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
        ("Oldest open transaction", ["db_oldest_transaction_age_seconds"]),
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

/// The charts, what happened meanwhile in words, and any other series one pick away.
private struct TrendsBody: View {
    var stats: WsModel.StatsTrends?
    var happened: Ws.Health.Events.List.Response?
    var only: Set<String>?

    @Environment(AppModel.self) private var model
    @State private var extra: String?

    var body: some View {
        if let stats, !stats.series.isEmpty {
            let window = DayTrends.window(stats)
            let charts = TrendCharts.recorded(in: stats)
                .map { (title: $0.title, series: $0.series.filter { only?.contains($0.key) ?? true }) }.filter { !$0.series.isEmpty }
            let events = happened.map { TrendEvents($0, in: window) }
            let moments = events?.moments ?? []
            let focus = model.healthTarget(on: .trends)
            VStack(alignment: .leading, spacing: 14) {
                FillingGrid(minimum: 380, spacing: 12) {
                    ForEach(charts, id: \.title) { title, series in
                        ChartCard(title: title, series: series, window: window, moments: moments)
                            .landsHere(series.contains { $0.key == focus?.metricKey } ? focus?.id : nil)
                    }
                }
                if let events { TrendEventList(events: events) }
                if only == nil {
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
                }
                if let extra, let serie = stats.series.first(where: { $0.key == extra }) {
                    ChartCard(title: serie.label, series: [HealthTrend(serie)], window: window, moments: moments)
                        .landsHere(extra == focus?.metricKey ? focus?.id : nil)
                }
            }
            // Led here for a series that has no chart of its own: it is picked.
            .onChange(of: focus?.id, initial: true) {
                guard only == nil, let key = focus?.metricKey, !charts.contains(where: { $0.series.contains { $0.key == key } }),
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

/// What the marks along the feet of the charts are, newest first. Pointing at a line marks its time in every chart.
private struct TrendEventList: View {
    var events: TrendEvents

    @Environment(\.trendCrosshair) private var crosshair
    @State private var showsAll = false

    private static let few = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SubHeading("What happened meanwhile")
            if events.rows.isEmpty {
                note("No restart, no change of version or settings and no failed sync.")
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(showsAll ? events.rows : Array(events.rows.prefix(Self.few))) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Image(systemName: row.moment.symbol)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(row.moment.color)
                            .frame(width: 17)
                            .accessibilityHidden(true)
                        Text(row.title).foregroundStyle(.fg).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(FindingWords.moment(row.moment.date)).foregroundStyle(.fgSubtle).monospacedDigit().fixedSize()
                    }
                    .font(.secondaryText)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .onHover { crosshair?.mark($0 ? row.moment.date : nil) }
                    .help(row.moment.detail ?? "")
                    .accessibilityElement(children: .combine)
                }
            }
            if events.rows.count > Self.few {
                Button(showsAll ? "Show Fewer" : "Show All \(events.rows.count.formatted())") {
                    withAnimation(Motion.move()) { showsAll.toggle() }
                }
                .buttonStyle(.link)
            }
            if let start = events.startsAt { note("Only what happened since \(FindingWords.moment(start)) is listed: there was too much before.") }
            if events.omitsConfiguration { note("Changes of the settings aren’t shown to this account.") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.secondaryText).foregroundStyle(.fgSubtle).fixedSize(horizontal: false, vertical: true)
    }
}

/// One chart with its name.
struct ChartCard: View {
    var title: String
    var series: [HealthTrend]
    var window: ClosedRange<Date>
    var moments: [HealthMoment] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.bodyText.weight(.semibold)).foregroundStyle(.fg)
            TrendChart(series: series, moments: moments, window: window, height: 140, isNamed: series.count > 1)
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous).strokeBorder(.line, lineWidth: 1)
        }
    }
}
