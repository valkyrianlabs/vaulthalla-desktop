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
        VStack(alignment: .leading, spacing: Theme.stackSpacing + 8) {
            if let findings = reading.findings {
                AttentionStack(findings: findings, node: node, isReachable: reading.isReachable)
                    .opacity(reading.isReachable ? 1 : 0.6)
            }
            between
            CheckList(reading: reading, node: node)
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
        .frame(maxWidth: .infinity, minHeight: 128, alignment: .bottomLeading)
        .accessibilityElement(children: .contain)
    }

    private func facts(_ headline: HealthHeadline) -> some View {
        HStack(spacing: 18) {
            if let detail = headline.detail { Text(detail).foregroundStyle(.fgMuted) }
            if let version = model.nodeProtocol(for: node.id)?.serverVersion { Text("Version \(version)") }
            if let uptime = reading.uptime { Text("Up \(uptime)") }
            if reading.isReachable, let at = reading.updatedAt {
                LiveMarker(help: "Updated \(at.formatted(date: .omitted, time: .standard)). Refreshes on its own while this page is open.")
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

/// The server's gate, behind the header: lit while the server answers. It drifts a little slower than the page and
/// fades as the page is read.
struct HealthArt: View {
    var isLit: Bool
    @State private var page: CGFloat = 1_000

    var body: some View {
        Image(.midnightGate)
            .resizable()
            .scaledToFill()
            .frame(height: 290)
            .frame(maxWidth: 760)
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.55),
                                       .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            }
            .mask { LinearGradient(stops: [.init(color: .black, location: 0.45), .init(color: .clear, location: 1)],
                                   startPoint: .top, endPoint: .bottom) }
            // Up behind the toolbar, where the page begins.
            .padding(.top, -60)
            .saturation(isLit ? 1 : 0)
            // Under the words on a narrow page, it steps back.
            .opacity((isLit ? 0.92 : 0.35) * (page < 600 ? 0.3 : 1))
            .animation(Motion.fade(.slow), value: page < 600)
            .animation(Motion.fade(.long), value: isLit)
            .visualEffect { [still = Motion.isReduced] content, proxy in
                let scrolled = max(0, -proxy.frame(in: .scrollView).minY)
                return content
                    .offset(y: still ? 0 : scrolled * 0.35)
                    .opacity(1 - min(scrolled / 190, 1))
            }
            .onGeometryChange(for: CGFloat.self) { $0.bounds(of: .scrollView)?.width ?? 1_000 } action: { page = $0 }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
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
                if width >= CheckRow.sparkWidth {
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
    @State private var hovering = false

    /// From here on there is room for the last day; and from there, for the name and the fact side by side.
    static let sparkWidth: CGFloat = 560
    private static let wide: CGFloat = 800

    var body: some View {
        let leads = model.canFollow(check.route, on: node)
        Button { model.follow(check.route) } label: { label(leads: leads) }
            .buttonStyle(.plain)
            .rowFocus()
            .disabled(!leads)
            .onHover { hovering = $0 && leads }
            .help(leads ? "Open \(check.title)" : "")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(check.title)
            .accessibilityValue(row.map { [$0.state.word, $0.fact, $0.figure].compactMap(\.self).joined(separator: ", ") } ?? "Loading")
            .accessibilityAddTraits(.isButton)
    }

    private func label(leads: Bool) -> some View {
        let trend = check.trendKey.flatMap { day?.drawable($0) }
        return HStack(spacing: 16) {
            Image(systemName: check.systemImage)
                .font(.system(size: 14))
                .foregroundStyle(.accentText)
                .frame(width: 34, height: 34)
                .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(Color.line, lineWidth: 1) }
            if width >= Self.wide {
                name.frame(width: 104, alignment: .leading)
                fact.frame(maxWidth: .infinity, alignment: .leading)
                figure
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        name
                        if width < Self.sparkWidth { EmptyView() } else { Spacer(minLength: 0); figure }
                    }
                    fact
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if width >= Self.sparkWidth {
                ZStack {
                    if row == nil {
                        Placeholder(width: 120, height: 2)
                    } else if let trend, let day {
                        Sparkline(trend: trend, window: day.window).opacity(isFresh ? 1 : 0.4)
                    }
                }
                .frame(width: 120, height: 26)
            }
            if let row {
                HealthStateChip(state: row.state)
            } else {
                HealthStateChip(state: .healthy).hidden().overlay { Capsule().fill(Color.surface3) }
            }
            Image(systemName: "chevron.forward")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovering ? Color.accentText : Color.fgFaint)
                .opacity(leads ? 1 : 0)
        }
        .font(.bodyText)
        .padding(.horizontal, 20)
        .frame(minHeight: 60)
        .padding(.vertical, 3)
        .background(hovering ? Color.surface1 : .clear)
        .contentShape(Rectangle())
    }

    private var name: some View {
        Text(check.title).font(.bodyText.weight(.semibold)).foregroundStyle(.fg).lineLimit(1)
    }

    @ViewBuilder private var fact: some View {
        if let row {
            RollingText(row.fact, color: isFresh ? .fgMuted : .fgFaint)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
        } else {
            Placeholder(width: 190).frame(height: 17)
        }
    }

    @ViewBuilder private var figure: some View {
        if let row {
            if let figure = row.figure {
                RollingText(figure, color: isFresh ? .fgMuted : .fgFaint).font(.secondaryText).lineLimit(1).fixedSize()
            }
        } else {
            Placeholder(width: 84)
        }
    }
}
