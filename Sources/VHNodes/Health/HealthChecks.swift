public import Foundation
public import VHContract
import VHCore

/// The states a person can act on. The server's "info" is not one of them: it is healthy, or idle where nothing
/// happened yet.
public enum HealthState: String, Sendable, Hashable, CaseIterable {
    case critical, warning, unknown, healthy, idle

    public var word: String {
        switch self {
        case .critical: "Critical"
        case .warning: "Warning"
        case .unknown: "Unknown"
        case .healthy: "Healthy"
        case .idle: "Idle"
        }
    }

    /// Worst first.
    var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// Of a finding.
    public init(findingSeverity severity: String) { self = SeverityRank.of(severity) == 0 ? .critical : .warning }

    static func worst(_ states: some Sequence<HealthState>) -> HealthState? { states.min { $0.order < $1.order } }
}

/// The seven checks of a server's Health overview, each in one row: the worst thing there is to say about it, its state
/// and the figure its sparkline shows. Severities, findings and values are the server's; this only sorts them and puts
/// them in words. The web console has the same seven (`web/src/features/health/overview/checks.ts`).
public enum HealthCheck: String, Sendable, Hashable, CaseIterable, Identifiable {
    case runtime, filesystem, storage, database, operations, sync, cost

    public var id: Self { self }

    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// The server's cards behind it, the leading one first.
    public var cardIDs: [String] {
        switch self {
        case .runtime: ["system.health", "system.threadpools", "system.connections", "system.trends"]
        case .filesystem: ["system.fuse", "system.fs_cache", "system.http_cache"]
        case .storage: ["system.storage", "system.retention"]
        case .database: ["system.db"]
        case .operations: ["system.operations"]
        case .sync: []
        case .cost: ["system.pricing_budget", "system.pricing_alerts", "system.pricing_vaults", "system.pricing_catalog",
                     "system.pricing_overrides", "system.pricing_providers"]
        }
    }

    /// The recorded series of its lead figure, where the server keeps one.
    public var trendKey: String? {
        switch self {
        case .runtime: "connections_active_ws"
        case .filesystem: "fuse_latency_avg_ms"
        case .database: "db_connections_total"
        case .operations: "operations_in_progress"
        case .storage, .sync, .cost: nil
        }
    }

    /// Raised on the storage card, but about files on their way between this server, its buckets and other servers.
    private static let syncClasses = Set([
        "sync_failing", "sync_stalling", "bucket_ahead", "bucket_stopped", "files_unsent", "never_sent", "server_joined",
        "outside_changes", "opaque_copy_behind", "opaque_copy_removed",
    ].map { "system.storage.\($0)" })

    /// The check a finding belongs to; nil for a card this build doesn't know.
    public init?(findingClass: String, cardID: String) {
        if Self.syncClasses.contains(findingClass) {
            self = .sync
        } else if let check = Self.allCases.first(where: { $0.cardIDs.contains(cardID) }) {
            self = check
        } else if cardID.hasPrefix("system.pricing") {
            self = .cost
        } else {
            return nil
        }
    }
}

extension HealthFindings.Finding {
    public var check: HealthCheck? { HealthCheck(findingClass: findingClass, cardID: cardID) }

    /// A card that could not be built raises "<card>.unavailable": nothing is known to be wrong, so the check is Unknown.
    var isUnchecked: Bool { findingClass.hasSuffix(".unavailable") }

    public var healthState: HealthState { HealthState(findingSeverity: severity) }
}

/// One check as its row says it.
public struct HealthCheckRow: Sendable, Hashable, Identifiable {
    public var check: HealthCheck
    public var state: HealthState
    /// The worst thing there is to say about it.
    public var fact: String
    /// The lead figure now: what the sparkline shows, where there is one.
    public var figure: String?

    public var id: HealthCheck { check }

    /// What the rows are made of besides the overview.
    public struct Context: Sendable {
        /// Worst first (``FindingStack``).
        public var findings: [HealthFindings.Finding]
        /// This server's disk; nil while it isn't known.
        public var disk: WsModel.TrashServer.Disk?
        /// What the sidebar's Sync row says while files are on their way.
        public var syncing: String?
        /// Buckets whose sync stalled or left files behind (``SyncFeed/troubled``). Each needs attention, as on Home.
        public var troubledSyncs: Int
        /// A file failed, if only in a round that still runs: "none failing" must not stand beside that.
        public var hasFailedFiles: Bool

        public init(findings: [HealthFindings.Finding] = [], disk: WsModel.TrashServer.Disk? = nil, syncing: String? = nil,
                    troubledSyncs: Int = 0, hasFailedFiles: Bool = false) {
            self.findings = findings
            self.disk = disk
            self.syncing = syncing
            self.troubledSyncs = troubledSyncs
            self.hasFailedFiles = hasFailedFiles
        }
    }

    /// `reachable: false`: the last readings stand, but nothing is known about the state now.
    public static func rows(_ overview: WsModel.DashboardOverview, _ context: Context, reachable: Bool = true)
        -> [HealthCheckRow] {
        let cards = Dictionary(overview.cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return HealthCheck.allCases.map { check in
            let own = context.findings.filter { $0.check == check }
            let calm = quiet(check, cards, context)
            // One that could not be checked is only the worst fact while nothing else is wrong.
            var worst = (own.first { !$0.isUnchecked } ?? own.first)?.message
            // A sync in trouble is news; a finding somebody has seen is not.
            if check == .sync, context.troubledSyncs > 0, !own.contains(where: { $0.state == .active }) { worst = nil }
            let reason = check.cardIDs.first.flatMap { cards[$0]?.unavailableReason }
            return HealthCheckRow(check: check, state: reachable ? state(check, own, cards, context) : .unknown,
                                  fact: worst ?? calm.fact ?? reason ?? "Not measured", figure: calm.figure)
        }
    }

    // MARK: State

    /// The count that says whether anything happened there yet. Zero is what the server's "info" means on these cards.
    private static let traffic = [
        "system.fuse": "ops", "system.fs_cache": "requests", "system.http_cache": "requests",
        "system.pricing_budget": "active_policies", "system.pricing_providers": "provider_policies",
        "system.pricing_vaults": "tracked_vaults",
    ]

    /// A card's state. `card` nil: the server didn't answer for it.
    public static func state(of card: WsModel.DashboardCardSummary?) -> HealthState {
        guard let card, card.available else { return .unknown }
        return switch card.severity {
        case "healthy": .healthy
        case "info": traffic[card.id].flatMap { card.metric($0)?.number } == 0 ? .idle : .healthy
        case "warning": .warning
        case "error": .critical
        default: .unknown
        }
    }

    private static func state(_ check: HealthCheck, _ own: [HealthFindings.Finding],
                              _ cards: [String: WsModel.DashboardCardSummary], _ context: Context) -> HealthState {
        let trouble: [HealthState] = check == .sync && context.troubledSyncs > 0 ? [.warning] : []
        if let worst = HealthState.worst(own.map { $0.isUnchecked ? .unknown : $0.healthState } + trouble) { return worst }
        if check == .sync {
            guard let buckets = cards["system.storage"]?.metric("s3")?.number else { return .unknown }
            return buckets > 0 ? .healthy : .idle
        }
        let states = check.cardIDs.enumerated().compactMap { index, id -> HealthState? in
            // An older server has fewer cards; only the leading one is missed.
            guard index == 0 || cards[id] != nil else { return nil }
            let state = state(of: cards[id])
            // Worse than anything this check has a finding for: the finding is another check's (a failing sync on the
            // storage card).
            let elsewhere = (state == .warning || state == .critical) && context.findings.contains { $0.cardID == id }
            // What a database measures is shown and never judged: how PostgreSQL does isn't this server's to answer for. Only
            // what the server itself raises a finding for counts, and that was looked at above.
            let isUnjudged = check == .database && (state == .warning || state == .critical)
            return elsewhere || isUnjudged ? .healthy : state
        }
        let known = HealthState.worst(states) ?? .unknown
        // Caches nobody used yet don't make a filesystem idle, and a quiet leading card isn't healthy because of them.
        return known == .healthy && states.first == .idle ? .idle : known
    }

    // MARK: Words

    /// What there is to say while nothing is wrong. nil: the server didn't measure it.
    private static func quiet(_ check: HealthCheck, _ cards: [String: WsModel.DashboardCardSummary], _ context: Context)
        -> (fact: String?, figure: String?) {
        func number(_ card: String, _ key: String) -> Int64? {
            cards[card]?.metric(key)?.number.flatMap { Int64(exactly: $0.rounded()) }
        }
        func shown(_ card: String, _ key: String) -> String? { cards[card]?.metric(key)?.display }

        switch check {
        case .runtime:
            let services = shown("system.health", "services")?.split(separator: "/")
                .compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) } ?? []
            return (services.count == 2 ? "\(services[0]) of \(services[1]) services running" : nil,
                    number("system.connections", "sessions").map { count($0, "session") })
        case .filesystem:
            let (ops, errors) = (number("system.fuse", "ops"), number("system.fuse", "alertable_errors"))
            let fact: String? = if ops == 0 {
                "No traffic since the server started"
            } else {
                errors.map { $0 == 0 ? "Nothing failed in the last hour" : "\(count($0, "operation")) failed in the last hour" }
            }
            return (fact, ops == 0 ? nil : shown("system.fuse", "avg_latency").map { "\($0) average" })
        case .storage:
            let vaults = number("system.storage", "vaults").map { count($0, "vault") }
            guard let disk = context.disk, disk.sizeBytes > 0 else { return (vaults, nil) }
            return ("\(ByteSize.text(disk.freeBytes)) free of \(ByteSize.text(disk.sizeBytes))", vaults)
        case .database:
            // The cache hit is shown and never judged: a cold cache on a quiet server is no problem.
            guard let used = number("system.db", "connections") else { return (nil, nil) }
            let most = number("system.db", "max_connections")
            return (shown("system.db", "cache_hit").map { "\($0) of reads came from cache" } ?? "Connected",
                    most.map { $0 > 0 ? "\(used.formatted()) of \(count($0, "connection"))" : count(used, "connection") }
                        ?? count(used, "connection"))
        case .operations:
            let failed = number("system.operations", "failed_24h")
            let (running, waiting) = (number("system.operations", "in_progress"), number("system.operations", "pending"))
            let parts = [(running ?? 0, "running"), (waiting ?? 0, "waiting")].filter { $0.0 > 0 }
                .map { "\($0.0.formatted()) \($0.1)" }
            return (failed.map(FailedOperations.sentence),
                    running == nil && waiting == nil ? nil : parts.isEmpty ? "Queue idle" : parts.joined(separator: ", "))
        case .sync:
            let buckets = number("system.storage", "s3")
            let having = buckets.map { "\(count($0, "vault")) with a bucket" }
            if context.troubledSyncs > 0 {
                return (context.troubledSyncs == 1 ? SyncSign.trouble.text : "\(context.troubledSyncs.formatted()) syncs need a look", having)
            }
            return (buckets == 0 ? "No vault has a bucket" : context.hasFailedFiles ? having : having.map { "\($0), none failing" },
                    context.syncing)
        case .cost:
            let policies = number("system.pricing_budget", "active_policies")
            let spent = shown("system.pricing_budget", "monthly_spend")
            if policies == 0 { return ("No budget is set", spent.map { "\($0) this month" }) }
            return (spent.map { "\($0) spent this month" } ?? policies.map { _ in "Within budget" },
                    policies.map { count($0, "budget") })
        }
    }

    static func count(_ value: Int64, _ one: String) -> String { "\(value.formatted()) \(one)\(value == 1 ? "" : "s")" }
}

/// The one answer to "is anything wrong".
public struct HealthHeadline: Sendable, Hashable {
    public var state: HealthState
    public var title: String
    public var detail: String?

    public init(state: HealthState, title: String, detail: String? = nil) {
        self.state = state
        self.title = title
        self.detail = detail
    }

    /// What nobody acknowledged or silenced asks for a person; the rest is still open and is counted, but isn't news.
    /// A sync in trouble asks too, unless a new finding about the syncs already does.
    public init(rows: [HealthCheckRow], findings: [HealthFindings.Finding], troubledSyncs: Int = 0) {
        let active = findings.filter { $0.state == .active }
        let syncs = active.contains { $0.check == .sync } ? 0 : troubledSyncs
        let fresh = active.count + syncs
        let seen = findings.filter { $0.state == .acknowledged }.count
        let silenced = findings.count - active.count - seen
        if let worst = HealthState.worst(findings.map(\.healthState) + (syncs > 0 ? [.warning] : [])) {
            if fresh > 0 {
                self.init(state: worst, title: "\(fresh.formatted()) thing\(fresh == 1 ? " needs" : "s need") attention",
                          detail: seen > 0 ? "\(seen.formatted()) more already seen" : nil)
            } else {
                self.init(state: worst, title: "Nothing new",
                          detail: seen > 0 ? "\(HealthCheckRow.count(Int64(seen), "problem")) still open, already seen"
                              : "\(silenced.formatted()) silenced, still open")
            }
            return
        }
        // A server can mark a check without sending a finding for it. Its chip shows that, so the title does too: "All is
        // well" never stands beside a Warning.
        let marked = rows.filter { $0.state == .critical || $0.state == .warning }
        if let worst = HealthState.worst(marked.map(\.state)) {
            self.init(state: worst, title: "\(HealthCheckRow.count(Int64(marked.count), "check")) need\(marked.count == 1 ? "s" : "") a look",
                      detail: marked.count == 1 ? marked[0].fact : nil)
            return
        }
        let unknown = rows.filter { $0.state == .unknown }.count
        if unknown > 0 {
            self.init(state: .unknown, title: "\(HealthCheckRow.count(Int64(unknown), "check")) can’t report",
                      detail: unknown < rows.count ? "The others found nothing wrong" : nil)
        } else {
            self.init(state: .healthy, title: "All is well")
        }
    }

    /// The server doesn't answer, or not yet again. `last`: when it last did.
    public static func unreachable(last: Date?, isConnecting: Bool = false, now: Date = .now) -> HealthHeadline {
        HealthHeadline(state: .unknown, title: isConnecting ? "Connecting to the server" : "Can’t reach the server",
                       detail: last.map { "Last reading \(FindingWords.moment($0, now: now))" } ?? "It may be restarting")
    }
}

extension WsModel.DashboardCardSummary {
    public func metric(_ key: String) -> WsModel.DashboardMetricSummary? { metrics.first { $0.key == key } }
}

extension WsModel.DashboardMetricSummary {
    private static let unknownWords: Set<String> = ["", "unknown", "n/a", "not available", "unavailable"]

    var number: Double? { numericValue.flatMap { $0.isFinite ? $0 : nil } }

    /// The value to show, or nil for "not available". Money is formatted from its number and ISO currency; a money
    /// metric without a number keeps the daemon's words ("not estimated"), never $0.00.
    public var display: String? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if Self.unknownWords.contains(text.lowercased()) { return nil }
        if let unit, unit.count == 3, unit.allSatisfy(\.isUppercase), let numericValue {
            return numericValue.formatted(.currency(code: unit))
        }
        return text
    }
}
