import Foundation
import VHContract
import VHNodes

/// The Overview's pages: the summary and the web console's five Health drill-downs.
nonisolated enum HealthPage: String, CaseIterable, Identifiable, Codable, Sendable {
    case summary, runtime, filesystem, storage, database, activity

    var id: Self { self }

    var title: String {
        switch self {
        case .summary: "Summary"
        case .runtime: "Runtime"
        case .filesystem: "Filesystem"
        case .storage: "Storage"
        case .database: "Database"
        case .activity: "Activity"
        }
    }

    var systemImage: String {
        switch self {
        case .summary: "gauge.with.dots.needle.67percent"
        case .runtime: "cpu"
        case .filesystem: "folder.badge.gearshape"
        case .storage: "externaldrive"
        case .database: "cylinder.split.1x2"
        case .activity: "chart.xyaxis.line"
        }
    }

    var subtitle: String {
        switch self {
        case .summary: "Health, storage and activity for this node."
        case .runtime: "Services, protocols and dependencies, worker pools and connected sessions."
        case .filesystem: "FUSE operations and their errors, the filesystem cache and the preview cache."
        case .storage: "Vault backends, the trash and retention cleanup."
        case .database: "What the server’s database holds and how busy it is."
        case .activity: "The operation queue, recent failures and trends over time."
        }
    }

    /// The check the page is about; nil for the summary, which is about them all.
    var check: HealthCheck? {
        switch self {
        case .summary: nil
        case .runtime: .runtime
        case .filesystem: .filesystem
        case .storage: .storage
        case .database: .database
        case .activity: .operations
        }
    }

    /// The checks whose findings the server sends here too: what is wrong with a sync or a bucket is raised by the storage card.
    var alsoShows: [HealthCheck] { self == .storage ? [.sync] : [] }

    func mark(_ reading: HealthReading) -> HealthPageMark? {
        guard let check, let findings = reading.findings else { return nil }
        return HealthPageMark(check, also: alsoShows, rows: reading.rows, findings: findings.findings)
    }
}

/// A panel on a Health page, named as the daemon's links name it (`/health/filesystem#fuse`).
nonisolated enum HealthAnchor: String, CaseIterable, Sendable {
    case systemHealth = "system-health"
    case threadPools = "thread-pools"
    case connections
    case fuse
    case fsCache = "fs-cache"
    case httpCache = "http-cache"
    case storageBackend = "storage-backend"
    case restoredServer = "restored-server"
    case database
    case retention
    case operationQueue = "operation-queue"
    case trends

    var page: HealthPage {
        switch self {
        case .systemHealth, .threadPools, .connections: .runtime
        case .fuse, .fsCache, .httpCache: .filesystem
        case .storageBackend, .restoredServer, .retention: .storage
        case .database: .database
        case .operationQueue, .trends: .activity
        }
    }

    /// The overview card that reports this panel's severity and issues.
    var cardID: String {
        switch self {
        case .systemHealth: "system.health"
        case .threadPools: "system.threadpools"
        case .connections: "system.connections"
        case .fuse: "system.fuse"
        case .fsCache: "system.fs_cache"
        case .httpCache: "system.http_cache"
        case .storageBackend, .restoredServer: "system.storage"
        case .database: "system.db"
        case .retention: "system.retention"
        case .operationQueue: "system.operations"
        case .trends: "system.trends"
        }
    }

    init?(cardID: String) {
        guard let anchor = Self.allCases.first(where: { $0.cardID == cardID }) else { return nil }
        self = anchor
    }
}

/// Where a warning leads: a Health page, scrolled to its panel, with the metric behind it marked; or another section
/// (budget warnings live under Cost). `id` changes on every request, so following the same warning twice scrolls again.
nonisolated struct HealthFocus: Equatable, Sendable {
    var page: HealthPage
    var anchor: HealthAnchor?
    /// The issue's code (`system.fuse.error_rate_elevated`) and the metric it's about (`alertable_error_rate`).
    var code: String?
    var metricKey: String?
    /// The failed operation a finding names.
    var operation: OperationReference?
    var id = UUID()

    func targets(_ anchor: HealthAnchor) -> Bool { self.anchor == anchor }
}

/// Where a daemon link (`href`) or card leads in Desktop.
nonisolated enum HealthRoute: Equatable {
    case health(HealthPage, HealthAnchor?)
    case section(NodeSection)
    /// A vault of the node, selected on its Vaults page.
    case vault(Int64)
    /// Cost ▸ Price Catalog: the console's `/settings#pricing` (choosing a pricing source, server #547).
    case priceCatalog

    /// The daemon's console routes: `/health`, `/health/<page>#<anchor>`, `/cost#<anchor>`, `/settings#pricing`. A card
    /// id settles a link that's missing or unknown to this build.
    init(href: String?, cardID: String? = nil) {
        if let href, let route = Self.parse(href) {
            self = route
        } else if let cardID, let anchor = HealthAnchor(cardID: cardID) {
            self = .health(anchor.page, anchor)
        } else if let cardID, cardID.hasPrefix("system.pricing") {
            self = .section(.cost)
        } else {
            self = .health(.summary, nil)
        }
    }

    /// A remedy's route, only when this build has a place for it: an unmapped route is not offered.
    init?(remedy href: String) {
        guard let route = Self.parse(href) else { return nil }
        self = route
    }

    private static func parse(_ href: String) -> HealthRoute? {
        let parts = href.split(separator: "#", maxSplits: 1).map(String.init)
        let path = parts.first ?? ""
        let fragment = parts.count > 1 ? parts[1] : nil
        if path == "/cost" || path.hasPrefix("/cost/") { return .section(.cost) }
        if path == "/sync" { return .section(.sync) }
        if path == "/sync/conflicts" { return .section(.syncConflicts) }
        if path.hasPrefix("/vaults/"), let id = Int64(path.dropFirst("/vaults/".count)) { return .vault(id) }
        if path == "/settings", fragment == "pricing" { return .priceCatalog }
        guard path == "/health" || path.hasPrefix("/health/") else { return nil }
        let anchor = fragment.flatMap(HealthAnchor.init(rawValue:))
        let pageName = path.dropFirst("/health".count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if pageName.isEmpty { return .health(anchor?.page ?? .summary, anchor) }
        guard let page = HealthPage(rawValue: pageName) else { return nil }
        // The database had its place on the Storage page; older servers still link there.
        if anchor == .database { return .health(.database, anchor) }
        return .health(page, anchor)
    }
}

extension AppModel {
    /// The focus a followed warning set on `anchor`'s panel, if it points there.
    func healthTarget(on anchor: HealthAnchor) -> HealthFocus? {
        healthTarget.flatMap { $0.targets(anchor) ? $0 : nil }
    }

    /// Shows a Health page of the selected node, optionally scrolled to a panel with a metric marked.
    func openHealth(_ page: HealthPage, anchor: HealthAnchor? = nil, code: String? = nil, metricKey: String? = nil,
                    operation: OperationReference? = nil) {
        healthPage = page
        healthTarget = anchor == nil && code == nil ? nil
            : HealthFocus(page: page, anchor: anchor, code: code, metricKey: metricKey, operation: operation)
        select(.overview)
    }

    /// Follows a daemon link: an attention item, a card's issue, a card.
    func openHealth(href: String?, cardID: String?, code: String? = nil, metricKey: String? = nil) {
        switch HealthRoute(href: href, cardID: cardID) {
        case .health(let page, let anchor):
            openHealth(page, anchor: anchor ?? cardID.flatMap(HealthAnchor.init(cardID:)), code: code,
                       metricKey: metricKey)
        case let route:
            follow(route)
        }
    }

    /// Shows the selected node's Cost ▸ Price Catalog tab.
    func openPriceCatalog() {
        UserDefaults.standard.set(CostTab.catalog.rawValue, forKey: CostTab.storageKey)
        select(.cost)
    }
}
