import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The Overview's first page: the state in words, what needs attention, then one row per check. The web console's Health
/// overview, in its words.
struct HealthSummary<Between: View>: View {
    var reading: HealthReading
    var node: Node
    /// What stands between what needs attention and the checks.
    @ViewBuilder var between: Between

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let findings = reading.findings {
                AttentionStack(findings: findings, node: node, isReachable: reading.isReachable, gap: Theme.stackSpacing + 8)
                    .opacity(reading.isReachable ? 1 : 0.6)
            }
            VStack(alignment: .leading, spacing: Theme.stackSpacing + 8) {
                between
                CheckList(reading: reading, node: node)
            }
        }
    }
}

// MARK: - The state in words

/// The page's title is its answer: "All is well", "2 things need attention". Below it what else there is to know, and
/// whether it is live.
struct HealthHeader: View {
    var reading: HealthReading
    var node: Node
    var query: NodeQuery<Ws.Stats.Dashboard.Overview>

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(node.displayName.uppercased())
                .eyebrow()
                .foregroundStyle(Color.accentText.opacity(0.8))
            if let headline = reading.headline {
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Image(systemName: headline.state.symbol)
                        .font(.system(size: 25, weight: .medium))
                        .foregroundStyle(headline.state.tone.color)
                        .contentTransition(Motion.isReduced ? .identity : .symbolEffect(.replace))
                        .accessibilityHidden(true)
                    Text(headline.title)
                        .font(.pageTitle)
                        .foregroundStyle(.fg)
                        .contentTransition(.opacity)
                        .accessibilityAddTraits(.isHeader)
                }
                .animation(Motion.fade(.base), value: headline)
                facts(headline)
            } else {
                HStack(spacing: 14) {
                    Placeholder(width: 28, height: 28)
                    Placeholder(width: 300, height: 26)
                }
                .frame(height: 39)
                Placeholder(width: 210).frame(height: 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        .accessibilityElement(children: .contain)
    }

    private func facts(_ headline: HealthHeadline) -> some View {
        HStack(spacing: 18) {
            if let detail = headline.detail { Text(detail).foregroundStyle(.fgMuted) }
            if let version = model.nodeProtocol(for: node.id)?.serverVersion { Text("Version \(version)") }
            if let uptime = reading.uptime { Text("Up \(uptime)") }
            if reading.isCurrent, let at = reading.updatedAt {
                LiveMarker(help: "Updated \(at.formatted(date: .omitted, time: .standard)). Refreshes on its own while this page is open.")
            } else if reading.isReachable, let at = reading.updatedAt {
                LateReading(at: at)
            } else if model.canTestConnection(for: node.id) {
                Button("Try Again") {
                    model.testConnection(for: node.id)
                    Task { await query.refresh() }
                }
                .controlSize(.small)
            }
        }
        .font(.secondaryText)
        .foregroundStyle(.fgSubtle)
        .monospacedDigit()
        .lineLimit(1)
    }
}

// MARK: - The checks

/// One row per check: its worst fact, its lead figure with the last day of it, and its state. Loading, the rows are there with
/// nothing in them yet; unreachable, they keep the last readings, dimmed.
struct CheckList: View {
    var reading: HealthReading
    var node: Node

    @State private var width: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Checks").font(.groupTitle).foregroundStyle(.fg).accessibilityAddTraits(.isHeader)
                Spacer()
                if width >= VitalRow.sparkWidth {
                    Text("Last 24 hours").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            ForEach(HealthCheck.allCases) { check in
                Rectangle().fill(Color.line).frame(height: 1)
                CheckRow(check: check, row: reading.row(check), day: reading.day, isFresh: reading.isReachable, width: width, node: node)
            }
        }
        .panelSurface()
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusPanel, style: .continuous))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct CheckRow: View {
    var check: HealthCheck
    /// nil while loading.
    var row: HealthCheckRow?
    var day: DayTrends?
    var isFresh: Bool
    var width: CGFloat
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        VitalRow(symbol: check.systemImage, title: check.title, state: row?.state, fact: row?.fact ?? "", figure: row?.figure,
                 trend: check.trendKey.flatMap { day?.drawable($0) }, window: day?.window, isFresh: isFresh, width: width,
                 leads: model.canFollow(check.route, on: node), help: "Open \(check.title)") { model.follow(check.route) }
    }
}
