import SwiftUI
import VHCore
import VHHome
import VHNodes

/// Home as a list: everything the map shows, in words. What VoiceOver, people who asked for less motion and transparency,
/// and narrow windows get first.
struct HomeList: View {
    var home: AppModel.Home

    var body: some View {
        let dashboard = home.dashboard, glance = dashboard.glance
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.stackSpacing + 8) {
                SectionHeader(eyebrow: "Home", title: glance.title,
                              subtitle: dashboard.welcome == nil ? glance.facts.joined(separator: " · ") : dashboard.headline)

                if let welcome = dashboard.welcome {
                    HomeWelcome(welcome: welcome)
                    if !dashboard.attention.isEmpty { HomeAttentionPanel(items: dashboard.attention) }
                } else {
                    if !dashboard.attention.isEmpty { HomeAttentionPanel(items: dashboard.attention) }
                    // What doesn't get on is among the attention already.
                    if !moving.isEmpty { HomeTrafficPanel(traffic: moving) }
                    AdaptiveColumns(minColumnWidth: 380) {
                        if let mac = dashboard.thisMac { ThisMacSummaryPanel(mac: mac) }
                        if let servers = dashboard.servers { ServersSummaryPanel(servers: servers) }
                    }
                    if !vaults.isEmpty { HomeVaultsPanel(vaults: vaults) }
                }
            }
            .padding(Theme.pagePadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollContentBackground(.hidden)
    }

    private var moving: [HomeRealm.Traffic] { home.realm.traffic.filter { $0.bytesPerSecond > 0 } }

    /// The servers' vaults; this Mac's are in its own panel.
    private var vaults: [HomeRealm.Card] {
        home.realm.whole.nodes.filter { $0.kind == .vault && $0.home != HomeRealm.mac }.compactMap { home.realm.cards[$0.id] }
    }
}

// MARK: - Moving now

/// The map's moving links in words.
private struct HomeTrafficPanel: View {
    var traffic: [HomeRealm.Traffic]

    @Environment(AppModel.self) private var model

    private static let shown = 8

    var body: some View {
        Panel(title: "Moving now", subtitle: "Between this Mac, your servers and their buckets, as they report it.") {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(traffic.prefix(Self.shown)) { one in
                    HomeRow(action: { one.target.map(model.open) }, help: "Open \(one.to)") {
                        Image(systemName: "arrow.left.arrow.right")
                            .foregroundStyle(.accentText)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                        Text("\(one.from) and \(one.to)").foregroundStyle(.fg).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(one.words).foregroundStyle(.fgMuted)
                            .monospacedDigit().lineLimit(1)
                    }
                }
                if traffic.count > Self.shown {
                    Text("and \(traffic.count - Self.shown) more").font(.secondaryText).foregroundStyle(.fgSubtle).padding(.leading, 34)
                }
            }
        }
    }
}

// MARK: - Vaults on servers

private struct HomeVaultsPanel: View {
    var vaults: [HomeRealm.Card]

    @Environment(AppModel.self) private var model
    @State private var showsAll = false

    private static let shown = 8

    var body: some View {
        Panel(title: "Vaults on your servers", subtitle: HomeVaultsPanel.count(vaults.count)) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(showsAll ? vaults : Array(vaults.prefix(Self.shown))) { vault in
                    HomeRow(action: { vault.target.map(model.open) }, help: vault.note ?? "Open \(vault.name)") {
                        Image(systemName: NodeSection.vaults.systemImage).foregroundStyle(.accentText).frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(vault.name).foregroundStyle(.fg).lineLimit(1)
                            Text(([vault.place] + vault.facts.map { $0.term == "Stored" ? $0.value : "\($0.term): \($0.value)" }).joined(separator: " · "))
                                .font(.secondaryText).foregroundStyle(.fgSubtle).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        StatusBadge(label: vault.status, tone: vault.tone.status)
                    }
                }
            }
        } actions: {
            if vaults.count > Self.shown {
                Button(showsAll ? "Show Fewer" : "Show All \(vaults.count)") { showsAll.toggle() }.controlSize(.small)
            }
        }
    }

    private static func count(_ n: Int) -> String { n == 1 ? "1 vault, the largest first on each server." : "\(n) vaults, the largest first on each server." }
}

// MARK: - Nothing yet

/// Nothing paired and no vault on this Mac: what to do first, and the saved nodes still waiting to pair.
struct HomeWelcome: View {
    var welcome: HomeDashboard.Welcome

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.stackSpacing) {
            Panel {
                if welcome.connectingToLocalServer, welcome.unpaired.isEmpty {
                    EmptyState(
                        "Connecting to this Mac's server",
                        systemImage: "desktopcomputer",
                        message: "Vaulthalla is installed on this Mac too. Desktop is pairing with it through your macOS account, so there's no code to compare."
                    ) {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    EmptyState(
                        welcome.unpaired.isEmpty ? "Add your first server" : "Pair this Mac with a server",
                        systemImage: "server.rack",
                        message: message
                    ) {
                        Button("Add Node…") { model.presentAddNode() }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.registryProblem != nil)
                        if welcome.offersThisMac {
                            Button("Vaults on This Mac") { model.showThisMacVaults() }
                        }
                    }
                }
            }
            if !welcome.unpaired.isEmpty {
                Panel(title: "Waiting to pair", subtitle: "Saved on this Mac, not paired yet.") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(welcome.unpaired) { node in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: "lock.laptopcomputer")
                                    .foregroundStyle(.fgSubtle)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(node.name).foregroundStyle(.fg)
                                    if let address = model.node(withID: node.id)?.endpoint.description {
                                        Text(address).font(.secondaryText).foregroundStyle(.fgSubtle)
                                    }
                                }
                                Spacer(minLength: 8)
                                Button("Pair This Mac…") { model.presentPairing(for: node.id) }
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }
    }

    private var message: String {
        let servers = "Add a Vaulthalla server from your network or by its address. This Mac pairs with it once, then shows its health, vaults and files here and in Finder."
        guard welcome.offersThisMac else { return servers }
        return servers + " This Mac can also hold vaults of its own, with their keys made and kept here."
    }
}

// MARK: - Needs attention

/// What needs a person across this Mac and the servers, most pressing first. Each row opens where it can be dealt with;
/// a node's finding keeps its menu (acknowledge, silence) as on All Nodes.
private struct HomeAttentionPanel: View {
    var items: [HomeDashboard.Attention]

    @Environment(AppModel.self) private var model
    @State private var showsAll = false

    private static let shown = 6

    var body: some View {
        Panel(title: "Needs attention", subtitle: "On this Mac and your servers, most pressing first.") {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(showsAll ? items : Array(items.prefix(Self.shown))) { item in
                    if case .finding(let node, let alert) = item.target {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Button { model.open(alert, on: node) } label: {
                                NodeAlertRow(alert: alert, node: item.subject, nodeID: node)
                            }
                            .buttonStyle(.plain)
                            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: Theme.radiusControl))
                            .help("Open \(alert.title) on \(item.subject)")
                            FindingActionsMenu(alert: alert, node: node)
                        }
                    } else {
                        Button { model.follow(item.target) } label: { HomeAttentionRow(item: item) }
                            .buttonStyle(.plain)
                            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: Theme.radiusControl))
                    }
                }
            }
        } actions: {
            if items.count > Self.shown {
                Button(showsAll ? "Show Fewer" : "Show All \(items.count)") { showsAll.toggle() }
                    .controlSize(.small)
            }
        }
    }
}

/// One item that isn't a node's finding: a vault of this Mac's, or a node this Mac lost or can't reach. Laid out as
/// ``NodeAlertRow`` is.
private struct HomeAttentionRow: View {
    var item: HomeDashboard.Attention

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: item.tone.symbol)
                .foregroundStyle(item.tone.status.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.subject)
                        .font(.eyebrowText)
                        .foregroundStyle(.fgMuted)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(.surface2, in: Capsule())
                    Text(item.title)
                        .fontWeight(.medium)
                        .foregroundStyle(.fg)
                        .lineLimit(1)
                    Text(item.space == .thisMac ? "This Mac" : "Server")
                        .font(.secondaryText)
                        .foregroundStyle(.fgFaint)
                }
                if let message = item.message {
                    Text(message)
                        .foregroundStyle(.fgMuted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.secondaryText)
                .foregroundStyle(hovering ? Color.fgMuted : Color.fgFaint)
        }
        .font(.bodyText)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(hovering ? Color.surface2 : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusControl))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - This Mac

/// The vaults this Mac holds: where each is stored and how it stands. Opens This Mac ▸ Vaults.
private struct ThisMacSummaryPanel: View {
    var mac: HomeDashboard.ThisMac

    @Environment(AppModel.self) private var model

    private static let shown = 6

    var body: some View {
        Panel(title: "This Mac", subtitle: subtitle) {
            VStack(alignment: .leading, spacing: 2) {
                if mac.vaults.isEmpty {
                    Text(mac.waitingToSync > 0 ? "A vault placed on this Mac is waiting in Vaulthalla Cloud ▸ Storage."
                         : "No vaults on this Mac yet. Vaults you make here keep their keys on this Mac.")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
                ForEach(mac.vaults.prefix(Self.shown)) { vault in
                    HomeRow(action: { model.showThisMacVaults() }, help: vault.sentence ?? vault.status) {
                        Image(systemName: "internaldrive")
                            .foregroundStyle(.accentText)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(vault.name).foregroundStyle(.fg).lineLimit(1)
                            Text(([vault.storedIn, vault.recoveredBy] + (vault.place.map { [$0] } ?? [])).joined(separator: " · "))
                                .font(.secondaryText)
                                .foregroundStyle(.fgSubtle)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        StatusBadge(label: vault.status, tone: vault.tone.status)
                    }
                }
                if mac.vaults.count > Self.shown {
                    Text("and \(mac.vaults.count - Self.shown) more")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .padding(.leading, 34)
                        .padding(.top, 2)
                }
            }
        } actions: {
            Button("Open Vaults") { model.showThisMacVaults() }
                .controlSize(.small)
        }
    }

    private var subtitle: String {
        guard !mac.vaults.isEmpty else { return "Vaults this Mac holds: their keys are made and kept here." }
        return [mac.headline, mac.detail].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Servers

/// The saved nodes in sidebar order: reachability, health and the figures each reported. Opens the node, or All Nodes.
private struct ServersSummaryPanel: View {
    var servers: HomeDashboard.Servers

    @Environment(AppModel.self) private var model

    var body: some View {
        Panel(title: "Servers", subtitle: subtitle) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(servers.rows) { row in
                    if let node = model.node(withID: row.id) {
                        ServerSummaryRow(row: row, node: node)
                    }
                }
            }
        } actions: {
            HStack(spacing: 8) {
                Button("All Nodes") { model.showAllNodes() }
                    .controlSize(.small)
                Button("Add Node…", systemImage: "plus.circle") { model.presentAddNode() }
                    .controlSize(.small)
                    .disabled(model.registryProblem != nil)
            }
        }
    }

    private var subtitle: String {
        [servers.status.headline, servers.status.detail].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct ServerSummaryRow: View {
    var row: HomeDashboard.ServerRow
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        let status = model.status(for: node)
        HomeRow(action: { model.selectNode(row.id) }, help: "Open \(row.name)") {
            StatusSymbol(tone: status.tone, pulse: status.isTransitional)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).foregroundStyle(.fg).lineLimit(1)
                Text(line(status))
                    .font(.secondaryText)
                    .foregroundStyle(row.needsAttention ? healthTone.color : Color.fgSubtle)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            switch row.action {
            case .pair?:
                Button("Pair This Mac…") { model.presentPairing(for: row.id) }
                    .controlSize(.small)
            case .pairAgain?:
                Button("Pair Again…") { model.presentPairing(for: row.id) }
                    .controlSize(.small)
            case nil:
                StatusBadge(label: status.label, tone: status.tone, pulse: status.isTransitional)
            }
        }
    }

    private var healthTone: StatusTone {
        if case .reported(let severity, _, _) = row.health { return StatusTone(severity: severity) }
        return .warn
    }

    /// "Healthy · 3 vaults · 1.2 GB", or why there's nothing current to say.
    private func line(_ status: NodeConnectionStatus) -> String {
        if let why = row.incompatibility { return why }
        var parts: [String]
        switch row.health {
        case .reported(let severity, let errors, let warnings):
            let counts = Severity.issueCount(errors: errors, warnings: warnings)
            parts = [Severity.headline(severity)] + (counts.isEmpty ? [] : [counts])
        case .checking: parts = ["Checking health…"]
        case .notShared: parts = ["Online"]
        case .notReported: parts = ["Online"]
        case .failed(let why): parts = [why]
        case .notConnected:
            switch status {
            case .notPaired: return "Not paired with this Mac yet."
            case .revoked: return "No longer accepts this Mac."
            case .offline:
                return model.needsPairingAgain(row.id) ? "Needs pairing again."
                    : model.offlineReason(for: row.id).map { "Offline: \($0)" } ?? "Not reachable from this Mac right now."
            case .connecting, .online: return "Connecting…"
            }
        }
        if let vaults = row.vaultCount { parts.append("\(vaults) vault\(vaults == 1 ? "" : "s")") }
        if let used = row.usedBytes, row.vaultCount != nil { parts.append(Format.bytes(used)) }
        if let open = row.openConflicts, open > 0 { parts.append("\(open) open sync conflict\(open == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }
}

/// A clickable row in a Home panel, highlighted under the pointer like the All Nodes alert rows.
private struct HomeRow<Content: View>: View {
    var action: () -> Void
    var help: String
    @ViewBuilder var content: Content

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            content
        }
        .font(.bodyText)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(hovering ? Color.surface2 : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusControl))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hovering = $0 }
        .opensByKey(radius: Theme.radiusControl, action)
        .help(help)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Open", action)
    }
}
