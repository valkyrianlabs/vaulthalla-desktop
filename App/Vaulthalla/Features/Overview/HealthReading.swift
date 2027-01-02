import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// A server's health as the app holds it now: what its answers say, put together once for the overview, the detail
/// pages and the inspector. The rules are ``HealthCheckRow``'s and ``FindingStack``'s; every value and severity is the
/// server's.
struct HealthReading {
    var overview: WsModel.DashboardOverview?
    /// The findings with their state, or what the overview tells of them on a server without the commands.
    var findings: HealthFindings?
    var day: DayTrends?
    /// Whether what is shown is what the server says now, and not only the last thing it said.
    var isReachable: Bool
    var updatedAt: Date?
    /// Nothing to show and no answer on its way.
    var failure: WsError?
    var rows: [HealthCheckRow] = []
    var headline: HealthHeadline?
    /// How long the server has been running, when it says.
    var uptime: String?

    init(_ queries: NodeQueries, sync: SyncFeed? = nil) {
        let source = Self.overview(queries)
        overview = source.value?.stats
        failure = source.error
        updatedAt = source.updatedAt
        isReachable = queries.isConnected && !Self.isSilent(source.refreshError ?? source.error)
        day = Self.trends(queries).value?.stats.map(DayTrends.init)
        guard let overview else {
            if !isReachable { headline = .unreachable(last: nil) }
            return
        }
        let listed = queries.hasHealthFindings ? queries.healthFindings(includeCatalog: true).value : nil
        let findings = listed.map { HealthFindings($0) } ?? HealthFindings(overview)
        self.findings = findings
        let disk = queries.supports(command: .trashServerGet) == .no ? nil
            : queries.query(Ws.Trash.Server.Get.self, .init()).value?.server.disk
        let stack = FindingStack(findings)
        let sign = sync?.sign, troubledSyncs = sync?.troubled ?? 0
        rows = HealthCheckRow.rows(overview, .init(findings: stack.attention + stack.silenced, disk: disk,
                                             syncing: sign == nil || troubledSyncs > 0 ? nil : SyncSign.moving.text,
                                             troubledSyncs: troubledSyncs, hasFailedFiles: sign == .trouble),
                                   reachable: isReachable)
        headline = isReachable
            ? HealthHeadline(rows: rows, findings: findings.findings, troubledSyncs: troubledSyncs) : .unreachable(last: updatedAt)
        uptime = overview.cards.first { $0.id == "system.health" }?.metric("uptime")?.display
    }

    func row(_ check: HealthCheck) -> HealthCheckRow? { rows.first { $0.check == check } }

    func card(_ id: String) -> WsModel.DashboardCardSummary? { overview?.cards.first { $0.id == id } }

    static func overview(_ queries: NodeQueries) -> NodeQuery<Ws.Stats.Dashboard.Overview> {
        queries.query(Ws.Stats.Dashboard.Overview.self, .init())
    }

    static func trends(_ queries: NodeQueries) -> NodeQuery<Ws.Stats.System.Trends> {
        queries.query(Ws.Stats.System.Trends.self, .init(windowHours: DayTrends.hours))
    }

    /// The server didn't answer, as opposed to refusing or failing.
    private static func isSilent(_ error: WsError?) -> Bool {
        switch error {
        case .disconnected, .timeout, .cancelled: true
        default: false
        }
    }
}

extension View {
    /// Keeps everything a ``HealthReading`` is made of fresh while the view is on screen.
    func observingHealth(_ queries: NodeQueries) -> some View { modifier(HealthObserver(queries: queries)) }
}

private struct HealthObserver: ViewModifier {
    var queries: NodeQueries

    func body(content: Content) -> some View {
        let findings = queries.hasHealthFindings ? queries.healthFindings(includeCatalog: true) : nil
        let disk = queries.supports(command: .trashServerGet) == .no ? nil : queries.query(Ws.Trash.Server.Get.self, .init())
        content
            .observing(HealthReading.overview(queries), polling: HealthPolling.overview)
            .observing(HealthReading.trends(queries), polling: HealthPolling.trends)
            .task(id: findings.map(ObjectIdentifier.init)) { await findings?.observe(polling: HealthPolling.overview) }
            .task(id: disk.map(ObjectIdentifier.init)) { await disk?.observe(polling: HealthPolling.trends) }
    }
}

extension HealthCheck {
    var systemImage: String {
        switch self {
        case .runtime: HealthPage.runtime.systemImage
        case .filesystem: HealthPage.filesystem.systemImage
        case .storage: HealthPage.storage.systemImage
        case .database: HealthPage.database.systemImage
        case .operations: "list.bullet.rectangle"
        case .sync: NodeSection.sync.systemImage
        case .cost: NodeSection.cost.systemImage
        }
    }

    /// Where the check is looked into.
    var route: HealthRoute {
        switch self {
        case .runtime: .health(.runtime, nil)
        case .filesystem: .health(.filesystem, nil)
        case .storage: .health(.storage, nil)
        case .database: .health(.database, nil)
        case .operations: .health(.activity, .operationQueue)
        case .sync: .section(.sync)
        case .cost: .section(.cost)
        }
    }
}

// MARK: - The inspector

/// The finding the inspector shows, and where its title was clicked.
struct InspectedFinding: Equatable {
    var node: NodeID
    /// ``HealthFindings/key(_:_:)``.
    var id: String
    /// Where the title stood when it was opened, in the window: it travels from there. nil from a menu or an alert.
    var origin: NSRect?
}

extension AppModel {
    /// Shows a finding beside the page: what it is, why, and what can be done.
    func inspect(_ id: String, on node: NodeID, from origin: NSRect? = nil) {
        withAnimation(Motion.move(.slow)) { inspectedFinding = InspectedFinding(node: node, id: id, origin: origin) }
    }

    func closeInspector() {
        withAnimation(Motion.move(.base, .exit)) { inspectedFinding = nil }
    }

    /// Follows a route on the node on screen.
    func follow(_ route: HealthRoute) {
        switch route {
        case .health(let page, let anchor): openHealth(page, anchor: anchor)
        case .section(let section): select(section)
        case .vault(let id):
            if let node = selectedNodeID { openVaultPage(id, on: node) }
        case .priceCatalog: openPriceCatalog()
        }
    }

    /// Whether this build and this node have the place a route leads to.
    func canFollow(_ route: HealthRoute, on node: Node) -> Bool {
        switch route {
        case .section(let section): sections(for: node).contains(section)
        default: true
        }
    }
}
