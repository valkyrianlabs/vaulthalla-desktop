import SwiftUI
import VHContract
import VHCore
import VHNodes

/// How often a Health page refreshes its panels (the web console's `DETAIL_POLL_MS`).
enum HealthPolling {
    static let detail: Duration = .seconds(15)
    static let overview: Duration = .seconds(15)
    /// Snapshots are written every few minutes; the trend payload is large.
    static let trends: Duration = .seconds(300)
}

/// The daemon's warnings and errors, worst first. Each one opens beside the page: why, since when, what can be done.
struct IssueList: View {
    var issues: [WsModel.DashboardIssueSummary]
    var node: NodeID

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sorted.enumerated()), id: \.offset) { index, issue in
                IssueRow(severity: issue.severity, title: nil, message: issue.message) {
                    model.inspect(issue.code, on: node)
                }
                if index < sorted.count - 1 {
                    Rectangle().fill(Color.line).frame(height: 1)
                }
            }
        }
        .padding(.horizontal, 4)
        .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(.line, lineWidth: 1)
        }
    }

    private var sorted: [WsModel.DashboardIssueSummary] {
        issues.sorted { Severity.rank($0.severity) < Severity.rank($1.severity) }
    }
}

/// One warning or error as a row that leads somewhere: icon, an optional title, the daemon's message, a chevron.
struct IssueRow: View {
    var severity: String
    var title: String?
    var message: String
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: Severity.symbol(severity))
                    .foregroundStyle(StatusTone(severity: severity).color)
                    .frame(width: 16)
                Group {
                    if let title {
                        Text("\(Text(title).fontWeight(.medium).foregroundStyle(Color.fg))  \(message)")
                    } else {
                        Text(message)
                    }
                }
                .foregroundStyle(.fgMuted)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.eyebrowText)
                    .foregroundStyle(hovering ? Color.fgSubtle : Color.fgFaint)
            }
            .font(.bodyText)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(hovering ? Color.surface2 : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Why, since when and what can be done")
    }
}

/// A named part of a Health page, closed until somebody wants it: what it holds in one line, its state, and its content. It
/// is open from the start when the server reports a problem there, or when a link leads to it. A failed read says why
/// in its place; its neighbours still show.
struct HealthDetailSection<R: WsRequest, Content: View, Actions: View>: View {
    var anchor: HealthAnchor
    var title: String
    var reading: HealthReading
    var query: NodeQuery<R>
    var subject: String
    var startsOpen = false
    /// Off for what is only measured: it has no state to show.
    var showsState = true
    /// What it holds, for the closed row.
    var summary: (R.Response) -> String?
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: (R.Response) -> Content

    @Environment(AppModel.self) private var model
    /// nil until somebody opens or closes it, or a link leads here.
    @State private var choice: Bool?
    @State private var flash = false

    private var card: WsModel.DashboardCardSummary? { reading.card(anchor.cardID) }

    var body: some View {
        let card = card
        let issues = card.map { $0.errors + $0.warnings } ?? []
        let isOpen = choice ?? (startsOpen || !issues.isEmpty)
        NamedDisclosure(title: title, summary: line(card), isOpen: Binding(get: { isOpen }, set: { choice = $0 })) {
            HStack(spacing: 10) {
                if query.refreshError != nil, reading.isReachable, let updated = query.updatedAt {
                    StatusBadge(label: "Last read \(FindingWords.moment(updated))", tone: .unknown)
                }
                if card != nil, showsState { HealthStateChip(state: reading.isReachable ? HealthCheckRow.state(of: card) : .unknown) }
            }
        } content: {
            VStack(alignment: .leading, spacing: 18) {
                actions
                if !issues.isEmpty, let node = model.selectedNodeID { IssueList(issues: issues, node: node) }
                switch query.state {
                case .idle, .loading:
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach([260, 200, 230], id: \.self) { Placeholder(width: $0) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 90, alignment: .leading)
                    .accessibilityElement()
                    .accessibilityLabel("Loading \(subject)")
                case .loaded(let value, _):
                    content(value).opacity(reading.isReachable ? 1 : 0.55)
                case .failed(let error):
                    HStack(spacing: 12) {
                        InlineProblem(error: error, subject: subject)
                        Spacer(minLength: 0)
                        Button("Try Again") { Task { await query.refresh() } }
                            .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                .strokeBorder(Color.accentFill, lineWidth: 2)
                .opacity(flash ? 0.9 : 0)
                .allowsHitTesting(false)
        }
        .task(id: model.healthTarget?.id) {
            guard model.healthTarget?.targets(anchor) == true else { return }
            choice = true
            withAnimation(Motion.fade(.base)) { flash = true }
            try? await Task.sleep(for: .seconds(1.4))
            withAnimation(Motion.fade(.long, .exit)) { flash = false }
        }
        .id(anchor)
    }

    private func line(_ card: WsModel.DashboardCardSummary?) -> String? {
        if let card, !card.available, let reason = card.unavailableReason { return reason }
        return query.value.flatMap(summary)
    }
}

extension HealthDetailSection where Actions == EmptyView {
    init(anchor: HealthAnchor, title: String, reading: HealthReading, query: NodeQuery<R>, subject: String,
         startsOpen: Bool = false, showsState: Bool = true, summary: @escaping (R.Response) -> String?,
         @ViewBuilder content: @escaping (R.Response) -> Content) {
        self.init(anchor: anchor, title: title, reading: reading, query: query, subject: subject, startsOpen: startsOpen,
                  showsState: showsState, summary: summary, actions: { EmptyView() }, content: content)
    }
}

// MARK: - What a page leads with

/// The top of a Health page: its checks in a sentence each, then the few figures that matter, each with its last day.
struct HealthLead: View {
    var reading: HealthReading
    /// The page's own first; what is wrong goes before it.
    var checks: [HealthCheck]
    var figures: [Figure]

    struct Figure: Identifiable {
        var label: String
        /// nil: the server didn't say, and the figure is left out.
        var value: String?
        var trendKey: String?
        var id: String { label }
    }

    private var ordered: [HealthCheck] {
        func isWrong(_ check: HealthCheck) -> Bool { [.critical, .warning].contains(reading.row(check)?.state) }
        return checks.filter(isWrong) + checks.filter { !isWrong($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(ordered) { check in
                    if let row = reading.row(check) {
                        HStack(alignment: .firstTextBaseline, spacing: 11) {
                            Image(systemName: row.state.symbol)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(row.state.tone.color)
                                .accessibilityLabel(row.state.word)
                            RollingText(row.fact, color: reading.isReachable ? .fg : .fgSubtle)
                                .font(.groupTitle)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Placeholder(width: 320, height: 18).frame(height: 24)
                    }
                }
                if !reading.isReachable, let headline = reading.headline {
                    Text([headline.title, headline.detail].compactMap(\.self).joined(separator: ". "))
                        .foregroundStyle(.fgMuted)
                }
            }
            StatGrid(minimum: 190, spacing: 12) {
                if reading.overview == nil {
                    ForEach(0..<4, id: \.self) { _ in FigureTile(figure: nil, reading: reading) }
                } else {
                    ForEach(figures.filter { $0.value != nil }) { FigureTile(figure: $0, reading: reading) }
                }
            }
        }
    }
}

private struct FigureTile: View {
    /// nil while loading.
    var figure: HealthLead.Figure?
    var reading: HealthReading

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let figure {
                Text(figure.label).font(.secondaryText).foregroundStyle(.fgSubtle).lineLimit(1)
                RollingText(figure.value ?? "", color: reading.isReachable ? .fg : .fgSubtle)
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(height: 27)
            } else {
                Placeholder(width: 90).frame(height: 17)
                Placeholder(width: 60, height: 20).frame(height: 27)
            }
            ZStack {
                if let key = figure?.trendKey, let day = reading.day, let trend = day.drawable(key) {
                    Sparkline(trend: trend, window: day.window).opacity(reading.isReachable ? 1 : 0.4)
                }
            }
            .frame(height: 30)
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxHeight: .infinity, alignment: .top)
        .panelSurface(radius: Theme.radiusCard)
        .accessibilityElement(children: .combine)
    }
}

extension Severity {
    /// Worst first: errors, warnings, then the rest.
    static func rank(_ severity: String) -> Int {
        switch severity {
        case "error": 0
        case "warning": 1
        case "unknown", "unavailable": 2
        default: 3
        }
    }
}
