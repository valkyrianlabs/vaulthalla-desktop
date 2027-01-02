import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

extension HealthMoment {
    var symbol: String {
        switch kind {
        case .started: "power"
        case .updated: "arrow.up.circle"
        case .opened, .changed: state?.symbol ?? "exclamationmark.circle"
        case .cleared: "checkmark.circle"
        case .syncFailed: "exclamationmark.arrow.triangle.2.circlepath"
        case .configured: "slider.horizontal.3"
        case .other: "circle"
        }
    }

    var color: Color {
        switch kind {
        case .opened, .changed: state?.tone.color ?? .fgMuted
        case .cleared: StatusTone.ok.color
        case .syncFailed: StatusTone.danger.color
        case .started, .updated, .configured, .other: .fgMuted
        }
    }
}

/// The server's events around a finding, asked for once when somebody looks: for an account that may read the audit trail
/// each answer is written there, so nothing polls.
struct FindingTimelineRead {
    private let newest: NodeQuery<Ws.Health.Events.List>
    private let opening: NodeQuery<Ws.Health.Events.List>?
    var timeline: FindingTimeline?

    /// nil when the server doesn't tell, doesn't know since when, or keeps it from this account.
    init?(of finding: HealthFindings.Finding, queries: NodeQueries) {
        guard queries.tellsHealthEvents, let opened = finding.why.openedAt else { return nil }
        newest = queries.query(Ws.Health.Events.List.self, FindingTimeline.request(opened: opened))
        if case .denied = newest.error { return nil }
        opening = newest.value?.truncated == true ? queries.query(Ws.Health.Events.List.self, FindingTimeline.opening(opened)) : nil
        timeline = newest.value.map { FindingTimeline(of: finding, newest: $0, opening: opening?.value) }
    }

    /// Nothing to show and no answer on its way.
    var failure: WsError? { timeline == nil ? newest.error : nil }

    fileprivate var ids: [ObjectIdentifier] { [ObjectIdentifier(newest)] + (opening.map { [ObjectIdentifier($0)] } ?? []) }

    fileprivate func observe() async {
        async let first: Void = newest.observe()
        async let second: Void? = opening?.observe()
        _ = await (first, second)
    }

    fileprivate func refresh() async { await newest.refresh() }
}

extension View {
    /// Keeps the events there while the finding is on screen, and asks again when it clears or comes back.
    func observing(_ read: FindingTimelineRead?, isRaised: Bool) -> some View {
        task(id: read?.ids) { await read?.observe() }
            .onChange(of: isRaised) { Task { await read?.refresh() } }
    }
}

/// "Around that time": what happened from an hour before the finding opened, newest first.
struct FindingTimelineSection: View {
    var read: FindingTimelineRead
    var node: Node

    private static let few = 6

    @State private var showsAll = false

    var body: some View {
        if let timeline = read.timeline {
            if !timeline.rows.isEmpty {
                content {
                    let shown = showsAll ? timeline.rows : Array(timeline.rows.prefix(Self.few))
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { Rectangle().fill(Color.line).frame(height: 1) }
                            FindingTimelineRow(row: row, node: node)
                            if row.isFollowedByGap {
                                Rectangle().fill(Color.line).frame(height: 1)
                                note("There were more in between, too many to list.").padding(.vertical, 9)
                            }
                        }
                    }
                    if timeline.rows.count > Self.few {
                        Button(showsAll ? "Show Fewer" : "Show All \(timeline.rows.count.formatted())") {
                            withAnimation(Motion.move()) { showsAll.toggle() }
                        }
                        .buttonStyle(.link)
                    }
                    note("Near in time, which doesn’t make any of it the cause.")
                    if timeline.omitsConfiguration { note("Changes of the configuration aren’t shown to this account.") }
                }
            }
        } else if let failure = read.failure {
            content { InlineProblem(error: failure, subject: "what happened around that time") }
        } else {
            content { ForEach([240, 200, 260], id: \.self) { Placeholder(width: $0).padding(.vertical, 6) } }
        }
    }

    private func content(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SubHeading("Around that time")
            content()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.secondaryText).foregroundStyle(.fgSubtle).fixedSize(horizontal: false, vertical: true)
    }
}

/// One event. A sync that failed opens its run.
private struct FindingTimelineRow: View {
    var row: FindingTimeline.Row
    var node: Node

    @Environment(AppModel.self) private var model
    @Environment(NodeQueries.self) private var queries
    @State private var showsRun = false
    #if DEBUG
    @State private var isRevealed = false
    #endif

    var body: some View {
        if let run = row.moment.run, queries.hasHealthDrilldown {
            Button { showsRun = true } label: { words(leads: true).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .rowFocus(radius: 4)
                .help("Show the sync run")
                .popover(isPresented: $showsRun, arrowEdge: .leading) {
                    NamedSyncRun(reference: run, queries: queries, clock: model.syncFeed(for: node.id)?.clock ?? .init()) {
                        showsRun = false
                        model.follow(.vault(run.vaultID))
                    }
                }
                #if DEBUG
                // A popover waits until its row is in view, as it is for whoever clicks it.
                .background { if isRevealed { FocusReveal(always: true).accessibilityHidden(true) } }
                .task {
                    guard HealthScene.current == HealthScene.run else { return }
                    try? await Task.sleep(for: .seconds(1))
                    isRevealed = true
                    try? await Task.sleep(for: .milliseconds(200))
                    showsRun = true
                }
                #endif
        } else {
            words(leads: false)
        }
    }

    private func words(leads: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: row.moment.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(row.moment.color)
                .frame(width: 17)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.title)
                        .fontWeight(row.moment.isOwn ? .semibold : .medium)
                        .foregroundStyle(.fg)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(FindingWords.moment(row.moment.date))
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .monospacedDigit()
                        .fixedSize()
                }
                if let detail {
                    Text(detail)
                        .font(.secondaryText)
                        .foregroundStyle(.fgMuted)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if leads {
                Image(systemName: "chevron.forward").font(.system(size: 10, weight: .semibold)).foregroundStyle(.accentText)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var detail: String? {
        let first = row.times > 1 ? "The first at \(FindingWords.moment(row.since))" : nil
        return [first, row.moment.detail].compactMap(\.self).joined(separator: ". ").nonEmpty
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// The events along the foot of a chart: a tick for each, and its symbol below where there is room for one.
struct MomentLane: View {
    var moments: [HealthMoment]
    /// Where a time stands, from the left of the lane; nil outside the chart.
    var place: (Date) -> CGFloat?

    /// The first ones come in along the axis; any later one comes by itself.
    @State private var hasArrived = false

    static let height: CGFloat = 26

    var body: some View {
        let placed = placed
        ZStack {
            ForEach(Array(placed.enumerated()), id: \.element.moment.id) { index, item in
                VStack(spacing: 2) {
                    Capsule().frame(width: 2, height: 6)
                    Image(systemName: item.moment.symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 13, height: 13)
                        .opacity(item.hasSymbol ? 1 : 0)
                }
                .foregroundStyle(item.moment.color)
                .popsIn(at: placed.count - 1 - index, of: placed.count, isArriving: !hasArrived)
                .contentShape(Rectangle())
                .help("\(item.moment.title), \(FindingWords.moment(item.moment.date))")
                // Of two that share a place, the one with the symbol answers to the pointer.
                .zIndex(item.hasSymbol ? 1 : 0)
                .position(x: item.x, y: Self.height / 2 + 1)
            }
        }
        .onAppear { hasArrived = true }
        // The list below the chart has them all in words.
        .accessibilityHidden(true)
    }

    private var placed: [(moment: HealthMoment, x: CGFloat, hasSymbol: Bool)] {
        var last: CGFloat?
        // From the newest back.
        return moments.compactMap { moment in
            guard let x = place(moment.date) else { return nil }
            let fits = last.map { abs($0 - x) >= 14 } ?? true
            if fits { last = x }
            return (moment, x, fits)
        }
    }
}
