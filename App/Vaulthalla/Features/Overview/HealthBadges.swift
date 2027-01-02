import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The node's warnings and errors where they're always in sight: a count on the sidebar's Overview row and a pill in
/// every node page's header. The pill opens the list; each item leads to the panel and row behind it. Nothing shows
/// while the node reports no issues, or when this account can't read stats.
extension View {
    func healthBadge(section: NodeSection, node: Node) -> some View {
        modifier(HealthSidebarBadge(isOverview: section == .overview, node: node))
    }
}

/// The severity read both share (`stats.dashboard.severity`, the console's health dot): small, polled once a minute.
@MainActor
private enum HealthSeverity {
    static let polling: Duration = .seconds(60)

    static func query(_ model: AppModel, _ node: Node) -> NodeQuery<Ws.Stats.Dashboard.Severity>? {
        guard let queries = model.liveQueries(for: node), queries.supports(command: .statsDashboardSeverity) != .no else {
            return nil
        }
        return queries.query(Ws.Stats.Dashboard.Severity.self)
    }

    /// A refusal (or a daemon without the command) won't change by polling; ask again only on a new view.
    static func polls(_ query: NodeQuery<Ws.Stats.Dashboard.Severity>) -> Duration? {
        switch query.error {
        case .denied, .unauthorized, .contractMismatch, .unknownCommand, .protocolUnsupported: nil
        default: polling
        }
    }

    /// What still asks for a person, as the Overview's title counts it; an older server counts everything.
    static func counts(_ stats: WsModel.DashboardSeverity) -> (errors: Int64, warnings: Int64) {
        (stats.unattendedErrorCount ?? stats.errorCount, stats.unattendedWarningCount ?? stats.warningCount)
    }

    /// Nothing while the server is away: what it last counted isn't how it is.
    static func issues(_ query: NodeQuery<Ws.Stats.Dashboard.Severity>, _ model: AppModel, _ node: Node) -> (count: Int64, tone: StatusTone)? {
        guard model.status(for: node) == .online, query.error == nil, let stats = query.value?.stats else { return nil }
        let counts = counts(stats)
        guard counts.errors + counts.warnings > 0 else { return nil }
        return (counts.errors + counts.warnings, counts.errors > 0 ? .danger : .warn)
    }
}

private struct HealthSidebarBadge: ViewModifier {
    var isOverview: Bool
    var node: Node

    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        if isOverview, let query = HealthSeverity.query(model, node) {
            let issues = HealthSeverity.issues(query, model, node)
            content
                .badge(issues.map { Text("\(Image(systemName: $0.tone.symbol)) \(min($0.count, 999))").foregroundStyle($0.tone.color) })
                .task(id: Key(query: ObjectIdentifier(query), polls: HealthSeverity.polls(query) != nil)) {
                    await query.observe(polling: HealthSeverity.polls(query))
                }
        } else {
            content
        }
    }

    private struct Key: Hashable {
        var query: ObjectIdentifier
        var polls: Bool
    }
}

/// "2 warnings" in a node page's header. Click it for what they are; click one to go there. On a health page it is about that
/// page's check and nothing else of the server, and says "Healthy" where there is nothing to count.
struct NodeHealthPill: View {
    var node: Node
    var page: HealthPage?

    @Environment(AppModel.self) private var model

    var body: some View {
        if let page {
            if let queries = model.liveQueries(for: node) {
                let reading = HealthReading(queries, sync: model.syncFeed(for: node.id))
                if reading.isReachable, let mark = page.mark(reading) {
                    if !mark.attention.isEmpty {
                        HealthCountPill(node: node, page: page, errors: Int64(mark.errors), warnings: Int64(mark.warnings))
                    } else if let state = mark.state {
                        HealthStateChip(state: state)
                    }
                }
            }
        } else if let query = HealthSeverity.query(model, node) {
            Group {
                if let stats = query.value?.stats, HealthSeverity.issues(query, model, node) != nil {
                    let counts = HealthSeverity.counts(stats)
                    HealthCountPill(node: node, page: nil, errors: counts.errors, warnings: counts.warnings)
                }
            }
            .task(id: ObjectIdentifier(query)) {
                await query.observe(polling: HealthSeverity.polls(query))
            }
        }
    }
}

private struct HealthCountPill: View {
    var node: Node
    var page: HealthPage?
    var errors: Int64
    var warnings: Int64

    @State private var showing = false

    var body: some View {
        let tone: StatusTone = errors > 0 ? .danger : .warn
        Button {
            showing.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: Severity.symbol(errors > 0 ? "error" : "warning"))
                Text(Severity.issueCount(errors: errors, warnings: warnings))
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }
            .font(.secondaryText.weight(.medium))
            .foregroundStyle(tone.color)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(tone.soft, in: Capsule())
            .overlay { Capsule().strokeBorder(tone.line, lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(page.map { "What needs attention in \($0.title) on \(node.displayName)" } ?? "What needs attention on \(node.displayName)")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            AttentionPopover(node: node, page: page) { showing = false }
        }
    }
}

/// What needs attention, worst first, each opening beside the Overview, or beside the health page it was opened from.
private struct AttentionPopover: View {
    var node: Node
    var page: HealthPage?
    var dismiss: () -> Void

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Needs attention").font(.bodyText.weight(.semibold)).foregroundStyle(.fg)
            if let queries = model.liveQueries(for: node) {
                let reading = HealthReading(queries)
                Group {
                    if let findings = reading.findings {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(page.flatMap { $0.mark(reading)?.attention } ?? FindingStack(findings).attention) { finding in
                                IssueRow(severity: finding.severity, title: finding.name, message: finding.message) {
                                    if page == nil { model.openHealth(.summary) }
                                    model.inspect(finding.id, on: node.id)
                                    dismiss()
                                }
                            }
                        }
                    } else if let error = reading.failure {
                        InlineProblem(error: error, subject: "health")
                    } else {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 50)
                    }
                }
                .observingHealth(queries)
            }
            Divider()
            Button("Show Overview") {
                model.openHealth(.summary)
                dismiss()
            }
            .buttonStyle(.link)
        }
        .padding(14)
        .frame(width: 420)
    }
}
