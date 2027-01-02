import AppKit
import Charts
import SwiftUI
import VHContract
import VHCore
import VHNodes

/// One finding, beside the page: what and since when, the rule and its values, the last day of the metric with the
/// moment it opened, what happened around then, what it is about, what can be done, and the actions. What the server didn't send has no heading and
/// no sentence.
struct FindingInspector: View {
    var inspected: InspectedFinding
    var node: Node
    var queries: NodeQueries

    @Environment(AppModel.self) private var model
    /// The finding as it was last raised: it stays readable after it cleared.
    @State private var last: HealthFindings.Finding?
    @State private var title = TitleTravel.Anchor()
    @State private var travel = TitleTravel()
    @State private var isFlying = false

    var body: some View {
        let reading = HealthReading(queries)
        // A card's issue names only the class: then the first finding of it.
        let listed = reading.findings?.findings ?? []
        let raised = listed.first { $0.id == inspected.id } ?? listed.first { $0.findingClass == inspected.id }
        VStack(spacing: 0) {
            header(raised ?? last)
            if let finding = raised ?? last {
                ScrollView {
                    FindingDetails(finding: finding, reading: reading, isRaised: raised != nil, title: title, isFlying: isFlying,
                                   node: node)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollContentBackground(.hidden)
                if raised != nil { footer(finding, reading: reading) }
            } else if reading.findings == nil {
                // A link into a server that hasn't answered yet.
                VStack(alignment: .leading, spacing: 14) {
                    Placeholder(width: 90, height: 24)
                    Placeholder(width: 220, height: 18)
                    Placeholder(width: 260)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Text("The server doesn’t report this any more.")
                    .foregroundStyle(.fgMuted)
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .font(.bodyText)
        .observingHealth(queries)
        .onChange(of: raised, initial: true) { _, now in if let now { last = now } }
        .onChange(of: inspected) { last = raised }
        .task(id: inspected) {
            guard let origin = inspected.origin, !Motion.isReduced else { return }
            isFlying = true
            // Its place exists once the inspector has laid out.
            await Task.yield()
            guard let name = (raised ?? last)?.name else { return isFlying = false }
            travel.fly(name, from: origin, to: title) { isFlying = false }
        }
    }

    private func header(_ finding: HealthFindings.Finding?) -> some View {
        HStack(spacing: 8) {
            Text([finding?.check?.title, "Finding details"].compactMap(\.self).joined(separator: " · "))
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
            Spacer()
            Button("Close", systemImage: "xmark") { model.closeInspector() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.fgSubtle)
                .keyboardShortcut(.cancelAction)
                .help("Close")
        }
        .padding(.horizontal, 20)
        .frame(height: 46)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.line).frame(height: 1) }
    }

    @ViewBuilder
    private func footer(_ finding: HealthFindings.Finding, reading: HealthReading) -> some View {
        let alert = NodeDigest.Alert(finding, canManage: reading.isReachable && reading.findings?.canManage == true)
        if alert.canManage || !alert.openableRemedies.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                FindingButtons(alert: alert, node: node.id)
                FindingStateLine(alert: alert, node: node.id)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 1) }
        }
    }
}

private struct FindingDetails: View {
    var finding: HealthFindings.Finding
    var reading: HealthReading
    var isRaised: Bool
    var title: TitleTravel.Anchor
    var isFlying: Bool
    var node: Node

    @Environment(AppModel.self) private var model
    @Environment(NodeQueries.self) private var queries

    var body: some View {
        let why = finding.why
        let events = FindingTimelineRead(of: finding, queries: queries)
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 10) {
                if isRaised {
                    StatusBadge(label: finding.healthState.word, tone: finding.healthState.tone)
                } else {
                    Label { Text("The server doesn’t report this any more.") } icon: { DrawnCheck() }
                        .foregroundStyle(.fgMuted)
                }
                Text(finding.name)
                    .font(.groupTitle)
                    .foregroundStyle(.fg)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .travelAnchor(title)
                    .opacity(isFlying ? 0 : 1)
                    .accessibilityAddTraits(.isHeader)
                Text(finding.message)
                    .foregroundStyle(.fgMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if isRaised { FindingSince(finding: finding) }
            }

            evidence(why)
            chart(events?.timeline?.moments ?? [])
            if let events { FindingTimelineSection(read: events, node: node).id(finding.id) }

            if !why.subjects.isEmpty {
                section("What it is about") {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(why.subjects.enumerated()), id: \.offset) { index, subject in
                            if index > 0 { Rectangle().fill(Color.line).frame(height: 1) }
                            SubjectRow(subject: subject, finding: finding)
                        }
                    }
                }
            }
            if let told = why.explanation {
                if let meaning = told.meaning { section("What it means") { prose(meaning) } }
                if !told.causes.isEmpty { section("Common causes") { points(told.causes, symbol: "circle.fill", size: 4) } }
                if !told.steps.isEmpty { section("What you can do") { points(told.steps, symbol: "arrow.forward", size: 10) } }
            }
            if !why.shell.isEmpty {
                section("In a terminal on the server") {
                    ForEach(why.shell, id: \.self) { ShellLineRow(shell: $0) }
                }
            }
            if let note = finding.mark?.note, !note.isEmpty { section("Note") { prose(note) } }
            Text(finding.findingClass)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.fgFaint)
                .textSelection(.enabled)
        }
        .observing(events, isRaised: isRaised)
    }

    // MARK: The rule

    @ViewBuilder
    private func evidence(_ why: FindingWhy) -> some View {
        if !why.evidence.isEmpty {
            VStack(spacing: 8) {
                ForEach(Array(why.evidence.enumerated()), id: \.offset) { _, item in
                    reading([item.label, FindingWords.window(item.windowSeconds)].compactMap(\.self).joined(separator: " "),
                            item.value.map { FindingWords.value($0, unit: item.unit) }, limit: FindingWords.limit(item))
                }
            }
        } else if let key = finding.metricKey, let metric = reading.card(finding.cardID)?.metric(key), let shown = metric.display {
            // Without evidence, the card's own reading of the metric the finding names.
            reading(metric.label, shown, limit: nil)
        }
    }

    private func reading(_ label: String, _ value: String?, limit: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.secondaryText).foregroundStyle(.fgSubtle)
            FlowLayout(spacing: 10, lineSpacing: 2) {
                if let value { RollingText(value).font(.system(size: 22, weight: .semibold)) }
                if let limit { Text(limit).foregroundStyle(.fgMuted).frame(minHeight: 27, alignment: .bottom) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    // MARK: The metric

    @ViewBuilder
    private func chart(_ moments: [HealthMoment]) -> some View {
        if let day = reading.day, let found = day.chart(of: finding) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(found.trend.label).font(.bodyText.weight(.medium)).foregroundStyle(.fg)
                    Spacer()
                    Text("24 hours").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
                FindingChart(trend: found.trend, window: day.window, limit: found.limit, openedAt: finding.why.openedAt,
                             tone: finding.healthState.tone, moments: moments)
            }
            .padding(14)
            .overlay { RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous).strokeBorder(Color.line, lineWidth: 1) }
        }
    }

    // MARK: Parts

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SubHeading(title)
            content()
        }
    }

    private func prose(_ text: String) -> some View {
        Text(text).foregroundStyle(.fgMuted).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    private func points(_ items: [String], symbol: String, size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: symbol).font(.system(size: size, weight: .semibold)).foregroundStyle(.accentText)
                        .frame(width: 12).accessibilityHidden(true)
                    prose(item)
                }
            }
        }
    }
}

/// What the finding is about: a vault leads to the vault, a failed operation to its place among the recent failures.
private struct SubjectRow: View {
    var subject: FindingWhy.Subject
    var finding: HealthFindings.Finding

    @Environment(AppModel.self) private var model

    var body: some View {
        if let vault = subject.vaultID {
            leading("Open the vault") { model.follow(.vault(vault)) }
        } else if let operation = subject.operation {
            leading("Show the failed operation") {
                model.openHealth(.activity, anchor: .operationQueue, code: finding.findingClass, operation: operation)
            }
        } else {
            words
        }
    }

    private func leading(_ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                words
                Image(systemName: "chevron.forward").font(.system(size: 10, weight: .semibold)).foregroundStyle(.accentText)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rowFocus(radius: 4)
        .help(help)
    }

    /// An operation's name is the server's word for it ("share_upload").
    private var title: String { subject.kind == "operation" ? Format.words(subject.title) : subject.title }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).fontWeight(.medium).foregroundStyle(.fg)
                Spacer(minLength: 8)
                if let at = subject.at {
                    Text(FindingWords.moment(at)).font(.secondaryText).foregroundStyle(.fgSubtle).monospacedDigit()
                }
            }
            if let detail = subject.detail {
                Text(detail).font(.secondaryText).foregroundStyle(.fgMuted).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A line to copy into a terminal. Vaulthalla never runs it.
private struct ShellLineRow: View {
    var shell: FindingWhy.ShellLine

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !shell.label.isEmpty { Text(shell.label).font(.secondaryText).foregroundStyle(.fgMuted) }
            HStack(alignment: .top, spacing: 8) {
                Text(shell.line).font(.secondaryCode).foregroundStyle(.fg).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(shell.line, forType: .string)
                    copied = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(copied ? "Copied" : "Copy")
                .task(id: copied) {
                    guard copied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                    copied = false
                }
            }
            .padding(10)
            .background(Color.canvas, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(Color.line, lineWidth: 1) }
        }
    }
}

/// The last day of the metric behind a finding, with the rule's limit when both are in one unit, the moment the finding
/// opened and, along its foot, what else happened. What is counted has bars, everything else a line with the range it moved
/// in behind it. It draws once.
struct FindingChart: View {
    var trend: HealthTrend
    var window: ClosedRange<Date>
    var limit: FindingWhy.Evidence?
    var openedAt: Date?
    var tone: StatusTone
    var moments: [HealthMoment] = []

    @State private var drawn = false
    @State private var crosshair = TrendCrosshair()

    var body: some View {
        let opened = openedAt.flatMap { window.contains($0) ? $0 : nil }
        let moments = moments.filter { window.contains($0.date) }
        let bars = trend.bars(in: window)
        let selected = crosshair.place(of: [trend], in: window)
        Chart {
            TrendBars(bars: bars, color: .accentFill, selected: selected)
            TrendBand(trend: trend, color: .accentFill, isSmooth: false)
            ForEach(Array((trend.isCount ? [] : trend.runs).enumerated()), id: \.offset) { index, run in
                ForEach(run, id: \.date) { point in
                    AreaMark(x: .value("Time", point.date), y: .value(trend.label, point.value), series: .value("Run", index),
                             stacking: .unstacked)
                        .foregroundStyle(LinearGradient(colors: [Color.accentFill.opacity(0.2), .clear], startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Time", point.date), y: .value(trend.label, point.value), series: .value("Run", index))
                        .foregroundStyle(Color.accentFill)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                }
            }
            if let threshold = limit?.threshold {
                RuleMark(y: .value("Limit", threshold))
                    .foregroundStyle(tone.color.opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            if let opened {
                RuleMark(x: .value("Opened", opened))
                    .foregroundStyle(Color.fgSubtle)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Text("opened \(FindingWords.moment(opened))").font(.eyebrowText).foregroundStyle(.fgMuted)
                    }
            }
            if let selected, let point = nearest(selected, bars) {
                PointMark(x: .value("Time", point.date), y: .value(trend.label, point.value))
                    .foregroundStyle(Color.accentText)
                    .symbolSize(trend.isCount ? 0 : 36)
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        Text("\(FindingWords.value(point.value, unit: trend.unit)) \(point.when)")
                            .font(.eyebrowText).monospacedDigit().foregroundStyle(.fg)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(Color.canvas, in: Capsule())
                            .overlay { Capsule().strokeBorder(Color.lineStrong, lineWidth: 1) }
                    }
            }
        }
        .chartXScale(domain: window)
        // The events have the foot of the chart to themselves.
        .chartYScale(domain: domain(bars), range: .plotDimension(startPadding: moments.isEmpty ? 0 : MomentLane.height))
        .chartXSelection(value: Binding(get: { crosshair.date }, set: { crosshair.point(at: $0, of: [trend], in: window) }))
        .animation(Motion.move(.instant), value: selected)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: trend.isCount ? 2 : 4)) { value in
                AxisGridLine().foregroundStyle(Color.line)
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(FindingWords.value(number, unit: trend.unit)).font(.eyebrowText).foregroundStyle(Color.fgSubtle)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                AxisValueLabel(format: .dateTime.hour()).font(.eyebrowText).foregroundStyle(Color.fgSubtle)
            }
        }
        .chartPlotStyle { plot in
            // Wider than the plot, for the words above it.
            plot.mask { Rectangle().padding(-40).scaleEffect(x: drawn ? 1 : 0, anchor: .leading) }
        }
        .chartOverlay { chart in
            GeometryReader { space in
                if !moments.isEmpty, let plot = chart.plotFrame.map({ space[$0] }) {
                    MomentLane(moments: moments) { chart.position(forX: $0) }
                        .frame(width: plot.width, height: MomentLane.height)
                        .offset(x: plot.minX, y: plot.maxY - MomentLane.height)
                        .transition(.opacity)
                }
            }
        }
        .frame(height: moments.isEmpty ? 170 : 170 + MomentLane.height)
        .padding(.top, opened == nil ? 0 : 12)
        .onAppear { withAnimation(Motion.move(.long)) { drawn = true } }
        .accessibilityLabel(summary(opened, bars))
        if let limit, let words = FindingWords.limit(limit) {
            HStack(spacing: 7) {
                Line().stroke(tone.color, style: StrokeStyle(lineWidth: 1, dash: [4, 3])).frame(width: 18, height: 1)
                Text(words)
            }
            .font(.secondaryText)
            .foregroundStyle(.fgMuted)
        }
    }

    /// From zero, with the limit inside even when the line never reached it.
    private func domain(_ bars: [HealthTrend.Bar]) -> ClosedRange<Double> {
        let own = trend.isCount ? 0...max(bars.map(\.value).max() ?? 0, 2) : trend.domain
        return own.lowerBound...max(own.upperBound, limit?.threshold ?? own.upperBound) * 1.12
    }

    /// The reading nearest to `date`, or the bar it is in.
    private func nearest(_ date: Date, _ bars: [HealthTrend.Bar]) -> (date: Date, value: Double, when: String)? {
        if trend.isCount {
            return bars.first { $0.from < date && date <= $0.to }.map {
                ($0.from.addingTimeInterval($0.to.timeIntervalSince($0.from) / 2), $0.value,
                 "from \(FindingWords.moment($0.from)) to \(FindingWords.moment($0.to))")
            }
        }
        return trend.points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .map { ($0.date, $0.value, "at \(FindingWords.moment($0.date))") }
    }

    private func summary(_ opened: Date?, _ bars: [HealthTrend.Bar]) -> String {
        var parts = ["\(trend.label), last 24 hours"]
        if trend.isCount {
            parts.append("\(FindingWords.value(bars.reduce(0) { $0 + $1.value }, unit: trend.unit)) in all")
        } else if let now = trend.points.last {
            parts.append("now \(FindingWords.value(now.value, unit: trend.unit))")
        }
        if let limit, let words = FindingWords.limit(limit) { parts.append(words) }
        if let opened { parts.append("opened \(FindingWords.moment(opened))") }
        return parts.joined(separator: ", ")
    }

    private struct Line: Shape {
        nonisolated func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}
