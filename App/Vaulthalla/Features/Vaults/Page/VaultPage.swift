import AppKit
import SwiftUI
import VHContract
import VHCore
import VHKeyBackup
import VHNodes
import VHTransport

/// The vault whose page the Vaults section shows.
struct VaultPageFocus: Equatable {
    var node: NodeID
    var vaultID: Int64
    /// A row whose detail is open from the start.
    var check: VaultCheck?
    /// The app opened on it, because it was there last.
    var isLastPage = false
}

extension AppModel {
    /// Opens a vault's page: how it is, and why.
    func openVaultPage(_ vaultID: Int64, on node: NodeID) {
        inspectedFinding = nil
        withAnimation(Motion.fade(.base)) { vaultPage = VaultPageFocus(node: node, vaultID: vaultID) }
        selectNode(node, section: .vaults)
    }

    /// Back to the list, with the vault selected in it.
    func closeVaultPage() {
        vaultToShow = vaultPage?.vaultID
        inspectedFinding = nil
        withAnimation(Motion.fade(.base)) { vaultPage = nil }
    }
}

/// One vault: is it all right, and if not, why. A line that says so, what the server found about it, a row for each thing it
/// rests on, and the trends for who wants them. A row opens its detail beside the page, as a finding does.
struct VaultPage: View {
    var node: Node
    var queries: NodeQueries
    var focus: VaultPageFocus

    @Environment(AppModel.self) private var model
    @State private var opened: VaultCheck?
    @State private var configuring: VaultSettingsSheet.Tab?
    @State private var addsBucket = false
    @State private var scroll = ArtScroll()
    /// The palette led to its trends.
    @State private var trendsAsked: UUID?

    private static let headerHeight: CGFloat = 184

    var body: some View {
        let detail = queries.query(Ws.Storage.Vault.Get.self, .init(id: focus.vaultID))
        let vault = detail.value?.vault
            ?? queries.query(Ws.Storage.Vault.List.self).value?.vaults.first { $0.id == focus.vaultID }
        Group {
            if let vault {
                page(vault)
            } else {
                unread(detail)
            }
        }
        .pageInspector(isShown: inspecting) {
            Group {
                if let vault, let inspected = model.inspectedFinding, inspected.node == node.id {
                    FindingInspector(inspected: inspected, node: node, queries: queries).id(vault.id)
                } else if let vault, let opened {
                    let reader = reader(vault)
                    VaultCheckInspector(check: opened, vault: vault, node: node, reader: reader, readings: readings(reader),
                                        health: health(vault, reader), onSettings: configure, onClose: { open(nil) })
                        .id(opened)
                } else {
                    Color.clear
                }
            }
            .environment(queries)
        }
        .toolbar { if let vault { tools(vault) } }
        // Escape closes what is open beside the page first, which has a button of its own for it, then the page.
        .background {
            if !inspecting.wrappedValue {
                Button("Back") { model.closeVaultPage() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
            }
        }
        .observing(detail)
        .vaulthallaSheet(item: $configuring) { tab in
            if let vault {
                VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: tab, addsBucket: addsBucket)
            }
        }
        .onAppear { opened = focus.check }
        // The app was last on it, and it is gone since: its server's vaults, and no word of an error nobody asked for.
        .onChange(of: detail.error) { _, error in
            if focus.isLastPage, vault == nil, case .notFound = error { model.vaultPage = nil }
        }
        .onChange(of: model.inspectedFinding) { _, now in if now != nil { opened = nil } }
    }

    // MARK: What it is made of

    private func reader(_ vault: WsModel.Vault) -> VaultReader { VaultReader(queries, .init(vault)) }

    private func readings(_ reader: VaultReader) -> VaultReadings {
        let row = model.recoveryKeys.rows(for: [node]).first { $0.vaultID == focus.vaultID && !$0.deleted }
        return reader.readings(key: row.flatMap(VaultKeyStanding.init))
    }

    private func health(_ vault: WsModel.Vault, _ reader: VaultReader) -> VaultHealth {
        let round = model.syncFeed(for: node.id)?.running.first { $0.vaultID == vault.id }?.round
        return VaultHealth(reader.subject, readings(reader), findings: reader.findings,
                           syncing: round.map { ["Syncing now", $0.timeLeftText].compactMap(\.self).joined(separator: ", ") },
                           reachable: reader.isReachable, isConnecting: queries.reach == .connecting, updatedAt: reader.updatedAt)
    }

    // MARK: The page

    private func page(_ vault: WsModel.Vault) -> some View {
        let reader = reader(vault)
        let health = health(vault, reader)
        return ScrollView {
            ArtHeader(height: Self.headerHeight) {
                VaultPageHeader(vault: vault, node: node, health: health, reader: reader)
            } backdrop: {
                NodeArt(node: node, scroll: scroll, isLit: health.headline != nil || health.isDenied,
                        isReachable: reader.isReachable)
            }
            VStack(alignment: .leading, spacing: 0) {
                if let findings = reader.findings {
                    AttentionStack(findings: findings, node: node, isReachable: reader.isReachable, gap: Theme.stackSpacing + 8)
                        .opacity(reader.isReachable ? 1 : 0.6)
                }
                if health.isDenied {
                    Panel {
                        EmptyState("Nothing to read here", systemImage: "lock",
                                   message: "Your role can’t read the statistics of this vault.")
                    }
                } else {
                    VStack(alignment: .leading, spacing: Theme.stackSpacing + 8) {
                        VaultCheckList(health: health, reader: reader, day: reader.day, isReachable: reader.isReachable, opened: opened) {
                            open($0 == opened ? nil : $0)
                        }
                        if reader.hasTrends {
                            VaultTrends(reader: reader)
                                .landsHere(trendsAsked)
                                .answersPalette { target in
                                    guard target == .vaultTrends(node.id, vault.id) else { return false }
                                    trendsAsked = UUID()
                                    return true
                                }
                        }
                    }
                }
            }
            .padding([.horizontal, .bottom], Theme.pagePadding)
            .padding(.top, Theme.stackSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .follows(scroll, height: Self.headerHeight)
        .environment(queries)
        // Anew when the node says what it has: an older server isn't asked for what it lacks.
        .task(id: Asked(subject: reader.subject, node: queries.nodeProtocol)) { await reader.observe() }
    }

    private struct Asked: Equatable {
        var subject: VaultHealth.Subject
        var node: NodeProtocol?
    }

    /// Before its name is known, or where this account may not know it.
    private func unread(_ detail: NodeQuery<Ws.Storage.Vault.Get>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.stackSpacing + 4) {
                VaultPageBack()
                if let error = detail.error {
                    ProblemPanel(problem: QueryProblem(error), node: node, subject: "this vault") { Task { await detail.refresh() } }
                } else {
                    LoadingPanel(subject: "this vault")
                }
            }
            .padding(Theme.pagePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .environment(queries)
    }

    // MARK: Beside it

    private var inspecting: Binding<Bool> {
        Binding(get: { opened != nil || model.inspectedFinding?.node == node.id }, set: { shown in
            guard !shown else { return }
            opened = nil
            model.inspectedFinding = nil
        })
    }

    private func open(_ check: VaultCheck?) {
        withAnimation(check == nil ? Motion.move(.base, .exit) : Motion.move(.slow)) {
            model.inspectedFinding = nil
            opened = check
        }
    }

    private func configure(_ tab: VaultSettingsSheet.Tab, _ adds: Bool) {
        addsBucket = adds
        configuring = tab
    }

    @ToolbarContentBuilder
    private func tools(_ vault: WsModel.Vault) -> some ToolbarContent {
        let choice = queries.query(Ws.Storage.Vault.Accessible.List.self).value?.vaults.first { $0.id == vault.id }
        ToolbarItemGroup(placement: .primaryAction) {
            if choice.map({ VaultChoice($0).access != .manageOnly }) ?? true {
                Button("Open Files", systemImage: "folder") { model.open(.vault(node.id, vault.id)) }
                    .help("The files of this vault")
            }
            Button("Vault Settings…", systemImage: "gearshape") { configure(.general, false) }
                .help("Name, quota, storage, sync and recovery settings for this vault")
            if let page = queries.nodeProtocol?.vaultPage(vault.id) {
                Button("Open in Web Console", systemImage: "safari") { NSWorkspace.shared.open(page) }
                    .help("This vault on \(page.host() ?? node.displayName), in your browser")
            }
        }
    }
}

/// Back to the list of vaults.
struct VaultPageBack: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.closeVaultPage() } label: { Label("All vaults", systemImage: "chevron.left").font(.bodyText) }
            .buttonStyle(.link)
            .foregroundStyle(.fgMuted)
            .keyboardShortcut("[", modifiers: .command)
            .help("Back to the list (⌘[)")
    }
}

// MARK: - The state in words

private struct VaultPageHeader: View {
    var vault: WsModel.Vault
    var node: Node
    var health: VaultHealth
    var reader: VaultReader

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VaultPageBack()
            HStack(spacing: 13) {
                VaultGlyph(isS3: reader.subject.hasBucket, size: 36)
                Text(vault.name)
                    .font(.pageTitle)
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .truncationMode(.middle)
                    .help(vault.name)
                    .accessibilityAddTraits(.isHeader)
            }
            if let headline = health.headline {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: headline.state.symbol)
                        .foregroundStyle(headline.state.tone.color)
                        .contentTransition(Motion.isReduced ? .identity : .symbolEffect(.replace))
                        .accessibilityLabel(headline.state.word)
                    Text(headline.title).foregroundStyle(.fg).fixedSize()
                    if let detail = headline.detail {
                        Text(detail).font(.bodyText).foregroundStyle(.fgMuted).lineLimit(1).truncationMode(.tail).help(detail)
                            // Long, it runs over the bright part of the picture.
                            .shadow(color: .canvas, radius: 3).shadow(color: .canvas, radius: 8)
                    }
                }
                .font(.groupTitle)
                .contentTransition(.opacity)
                .animation(Motion.fade(.base), value: headline)
            } else if !health.isDenied {
                HStack(spacing: 9) {
                    Placeholder(width: 18, height: 18)
                    Placeholder(width: 170, height: 15)
                }
                .frame(height: 22)
            }
            facts
        }
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        .accessibilityElement(children: .contain)
    }

    private var facts: some View {
        HStack(spacing: 18) {
            Text(node.displayName)
            Text(VaultRow(vault: vault).storageLabel)
            if let buckets = vault.bucketsText { Text(buckets).truncationMode(.middle).help(buckets) }
            if reader.isCurrent, let at = reader.updatedAt {
                LiveMarker(help: "Updated \(at.formatted(date: .omitted, time: .standard)). Refreshes on its own while this page is open.")
                    .fixedSize()
            } else if reader.isReachable, let at = reader.updatedAt {
                LateReading(at: at).fixedSize()
            } else if !reader.isReachable, model.canTestConnection(for: node.id) {
                Button("Try Again") {
                    model.testConnection(for: node.id)
                    Task { await reader.base.refresh() }
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
        .font(.secondaryText)
        .foregroundStyle(.fgSubtle)
        .monospacedDigit()
        .lineLimit(1)
    }
}

// MARK: - The rows

private struct VaultCheckList: View {
    var health: VaultHealth
    var reader: VaultReader
    var day: DayTrends?
    var isReachable: Bool
    var opened: VaultCheck?
    var open: (VaultCheck) -> Void

    @State private var width: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Checks").font(.groupTitle).foregroundStyle(.fg).accessibilityAddTraits(.isHeader)
                Spacer()
                if width >= VitalRow.sparkWidth, day != nil {
                    Text("Last 24 hours").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            ForEach(health.rows) { row in
                VStack(spacing: 0) {
                    Rectangle().fill(Color.line).frame(height: 1)
                    VitalRow(symbol: row.check.systemImage, title: row.check.title, state: row.state, fact: row.fact, figure: row.figure,
                             trend: reader.hasTrend(row.check) ? row.check.trendKey.flatMap { day?.drawable($0) } : nil, window: day?.window, isFresh: isReachable,
                             width: width, nameWidth: 164, isOpen: opened == row.check,
                             help: "Why, and what can be done") { open(row.check) }
                }
                .transition(.opacity)
            }
        }
        // A row that turns out to be there, as the cost does, comes in its place.
        .animation(Motion.fade(.base), value: health.rows.map(\.check))
        .panelSurface()
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusPanel, style: .continuous))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

extension VaultCheck {
    var systemImage: String {
        switch self {
        case .sync: NodeSection.sync.systemImage
        case .storage: "externaldrive"
        case .activity: "chart.xyaxis.line"
        case .protection: "lock.shield"
        case .shares: NodeSection.shares.systemImage
        case .cost: NodeSection.cost.systemImage
        }
    }
}

// MARK: - Trends

/// What the server recorded of the vault over a day, a week or a month, for who opens it. Nothing is asked before.
private struct VaultTrends: View {
    var reader: VaultReader

    @AppStorage("vaultTrendsOpen") private var isOpen = false
    @State private var hours: Int64 = 168
    @State private var crosshair = TrendCrosshair()

    #if DEBUG
    private static let debugHours = Int64(UserDefaults.standard.integer(forKey: "VHDebugVaultTrends"))
    #endif

    private static let charts: [(title: String, keys: [String], needsBucket: Bool)] = [
        ("Stored", ["capacity_logical_size", "capacity_physical_size"], false),
        ("Changes in 24 hours", ["activity_mutations_24h"], false),
        ("Sent and received in 24 hours", ["sync_bytes_24h"], true),
        ("Failed syncs in 24 hours", ["sync_errors_24h", "sync_failed_ops_24h"], true),
        ("In the trash", ["retention_trash_bytes"], false),
    ]

    var body: some View {
        NamedDisclosure(title: "Trends", summary: reader.subject.hasBucket ? "What it stored, changed and synced over a day, a week or a month"
            : "What it stored and changed over a day, a week or a month", isOpen: $isOpen) {
            if isOpen { TrendWindowPicker(hours: $hours) }
        } content: {
            content(reader.trends(hours: hours)).id(hours).transition(.opacity)
        }
        .environment(\.trendCrosshair, crosshair)
        .animation(Motion.fade(.base), value: hours)
        #if DEBUG
        .onAppear { if Self.debugHours > 0 { hours = Self.debugHours } }
        #endif
    }

    @ViewBuilder
    private func content(_ query: NodeQuery<Ws.Stats.Vault.Trends>) -> some View {
        Group {
            switch query.state {
            case .idle, .loading:
                // As tall as the charts, so that nothing below jumps when they come.
                FillingGrid(minimum: 380, spacing: 12) {
                    ForEach(Self.charts.filter { !$0.needsBucket || reader.subject.hasBucket }, id: \.title) { _ in
                        RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous).fill(Color.surface1).frame(height: 216)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("Loading trends")
            case .failed(let error):
                HStack(spacing: 12) {
                    InlineProblem(error: error, subject: "this vault’s trends")
                    Spacer(minLength: 0)
                    Button("Try Again") { Task { await query.refresh() } }.controlSize(.small)
                }
                .frame(minHeight: 60)
            case .loaded(let answer, _):
                let charts = answer.stats.map { stats in
                    Self.charts.filter { !$0.needsBucket || reader.subject.hasBucket }
                        .map { ($0.title, HealthTrend.pick($0.keys, from: stats)) }.filter { !$0.1.isEmpty }
                } ?? []
                if let stats = answer.stats, !charts.isEmpty {
                    FillingGrid(minimum: 380, spacing: 12) {
                        ForEach(charts, id: \.0) { title, series in
                            ChartCard(title: title, series: series, window: DayTrends.window(stats))
                        }
                    }
                    .opacity(reader.isReachable ? 1 : 0.55)
                } else {
                    Text("Nothing is recorded for the last \(TrendWindowPicker.words(hours)) yet. The server takes a reading every few minutes.")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                }
            }
        }
        .observing(query, polling: HealthPolling.trends)
    }
}

// MARK: - The key

extension VaultKeyStanding {
    /// As Recovery Keys has it; nil while that doesn't know.
    init?(_ row: VaultKeyRow) {
        let (state, fact): (HealthState, String)
        switch row.status {
        case .backedUp: (state, fact) = (.healthy, "Key backed up")
        case .needsBackup: (state, fact) = (.warning, "Its key needs a backup")
        case .rotating(let missing): (state, fact) = missing.isEmpty ? (.healthy, "Key rotation under way") : (.warning, "Its new key needs a backup")
        case .mismatch: (state, fact) = (.critical, "The key in 1Password is not the one in use")
        case .keyUnavailable: (state, fact) = (.critical, "The server can’t use its key")
        case .unknown: return nil
        }
        self.init(state: state, fact: fact, detail: row.stateDetail)
    }
}
