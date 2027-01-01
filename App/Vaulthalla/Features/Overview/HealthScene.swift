#if DEBUG
import Foundation
import Synchronization
import VHContract
import VHNodes
import VHTransport

/// PREVIEW DATA scenes of "Home lab"'s health: `-VHDebugHealth quiet|one|many|inspector|older|resolved|unreachable|loading`.
/// Without it, three findings, of which one is acknowledged and one silenced.
///
/// `inspector` is `one` with the finding open; `older` the same from a server that sends no reasons; `resolved` is `one`,
/// whose finding clears at the next read; `unreachable` answers once and never again; `loading` never answers.
nonisolated enum HealthScene: String {
    case quiet, one, many, inspector, older, resolved, unreachable, loading

    static let current = UserDefaults.standard.string(forKey: "VHDebugHealth").flatMap(HealthScene.init)

    /// Whether the server has gone on: set by `DebugSnapshot` once the first answers are on screen.
    static let moved = Mutex(false)

    static var hasMoved: Bool { moved.withLock { $0 } }

    /// The stats and findings commands, which the scenes hold up.
    static func isHealth(_ command: WsCommand) -> Bool {
        command.rawValue.hasPrefix("stats.") || command.rawValue.hasPrefix("health.") || command == .trashServerGet
    }

    static func hold(_ command: WsCommand) async throws(WsError) {
        guard isHealth(command) else { return }
        switch current {
        case .loading: try? await Task.sleep(for: .seconds(600))
        case .unreachable where hasMoved: throw .timeout
        default: break
        }
    }

    /// The classes active in the scene; nil leaves the preview's own three.
    static var active: [String]? {
        switch current {
        case nil: nil
        case .quiet: []
        case .resolved where hasMoved: []
        case .one, .inspector, .older, .resolved, .unreachable, .loading: ["system.fuse.error_rate_elevated"]
        case .many: ["system.operations.stalled", "system.fuse.error_rate_elevated", "system.storage.degraded_vaults",
                     "system.db.connections_high", "system.pricing.warnings"]
        }
    }

    /// The overview with exactly the scene's findings: a card without one is healthy.
    static func applied(to base: WsModel.DashboardOverview) -> WsModel.DashboardOverview {
        guard let active else { return base }
        var overview = base
        let known = Dictionary((base.attention + more).map { ($0.code, $0) }, uniquingKeysWith: { first, _ in first })
        overview.attention = active.compactMap { known[$0] }
        overview.errorCount = Int64(overview.attention.filter { $0.severity == "error" }.count)
        overview.warningCount = Int64(overview.attention.count) - overview.errorCount
        overview.overallStatus = overview.errorCount > 0 ? "error" : overview.warningCount > 0 ? "warning" : "healthy"
        overview.sections = base.sections.map { section in
            var section = section
            let cards = Set(base.cards.filter { $0.sectionID == section.id }.map(\.id))
            let issues = overview.attention.filter { cards.contains($0.cardID) }
            section.errorCount = Int64(issues.filter { $0.severity == "error" }.count)
            section.warningCount = Int64(issues.count) - section.errorCount
            return section
        }
        overview.cards = base.cards.map { card in
            var card = card
            if card.id == "system.pricing_catalog" { (card.available, card.unavailableReason, card.severity) = (true, nil, "healthy") }
            let issues = overview.attention.filter { $0.cardID == card.id }.map {
                WsModel.DashboardIssueSummary(code: $0.code, severity: $0.severity, message: $0.message, href: $0.href,
                                              metricKey: $0.metricKey)
            }
            card.errors = issues.filter { $0.severity == "error" }
            card.warnings = issues.filter { $0.severity != "error" }
            if let worst = issues.first { card.severity = worst.severity }
            else if card.available, card.severity != "info" { card.severity = "healthy" }
            if card.id == "system.fuse", issues.isEmpty {
                card.metrics = card.metrics.map { metric in
                    var metric = metric
                    if metric.key == "alertable_error_rate" { (metric.value, metric.numericValue, metric.tone) = ("0.04%", 0.0004, "healthy") }
                    if metric.key == "alertable_errors" { (metric.value, metric.numericValue) = ("0", 0) }
                    return metric
                }
            }
            if card.id == "system.db", !issues.isEmpty {
                card.metrics = card.metrics.map { metric in
                    var metric = metric
                    if metric.key == "connections" { (metric.value, metric.numericValue) = ("86", 86) }
                    return metric
                }
            }
            if issues.isEmpty {
                card.metrics = card.metrics.map { metric in
                    var metric = metric
                    if metric.tone == "warning" { (metric.value, metric.numericValue, metric.tone) = ("0", 0, "healthy") }
                    return metric
                }
            }
            return card
        }
        return overview
    }

    private static let more: [WsModel.DashboardOverview.AttentionItem] = [
        .init(code: "system.operations.stalled", severity: "error", cardID: "system.operations", title: "Operation Queue",
              message: "3 operations have made no progress for more than 15 minutes.",
              href: "/health/activity#operation-queue", metricKey: "stalled"),
        .init(code: "system.db.connections_high", severity: "warning", cardID: "system.db", title: "Database Health",
              message: "86 of 100 database connections are in use.", href: "/health/storage#database",
              metricKey: "connections"),
    ]

    // MARK: The reasons a server with `health.evidence` sends

    static func why(_ code: String, now: Int64) -> FindingWhy? {
        guard current != .older else { return nil }
        let at = { (ago: Int64) in Date(timeIntervalSince1970: TimeInterval(now - ago)) }
        switch code {
        case "system.fuse.error_rate_elevated":
            return FindingWhy(
                evidence: [
                    .init(rule: "error_rate", label: "Operations that failed", metricKey: "alertable_error_rate", value: 0.0229,
                          unit: "ratio", comparison: "gt", threshold: 0.02, windowSeconds: 900),
                ],
                subjects: [
                    .init(kind: "vault", id: "3", name: "Offsite Backup (preview)",
                          detail: "Read failed with an input/output error, 38,406 times", at: at(240)),
                    .init(kind: "vault", id: "1", name: "Family Photos", detail: "Write failed, 18 times", at: at(4_100)),
                ],
                openedAt: at(4 * 3_600 + 1_260), openedOften: 3,
                explanation: .init(
                    meaning: "Programs reading files in a mounted vault get an error instead of the file. Nothing is lost: the files are still in the vault.",
                    causes: ["The bucket behind the vault is slow or refuses requests.",
                             "The server's disk is failing or full."],
                    steps: ["Open the vault and look at its last sync.", "Check the disk the server keeps its cache on."]),
                shell: [.init(label: "The filesystem's last errors",
                              line: "journalctl -u vaulthalla --since -1h | grep -i fuse")])
        case "system.operations.stalled":
            return FindingWhy(
                evidence: [.init(rule: "stalled", label: "Operations without progress", metricKey: "stalled",
                                 value: 3, comparison: "gt", threshold: 0)],
                subjects: [.init(kind: "operation", id: "8812", name: "Move of /2026/Q3", detail: "Offsite Backup (preview)", at: at(1_500))],
                openedAt: at(1_500), openedOften: 1)
        case "system.storage.degraded_vaults":
            return FindingWhy(
                subjects: [.init(kind: "vault", id: "3", name: "Offsite Backup (preview)", detail: "Upstream returned 503 Slow Down", at: at(3_400))],
                openedAt: at(3_400), openedOften: 1)
        case "system.db.connections_high":
            return FindingWhy(
                evidence: [.init(rule: "connections", label: "Connections in use", metricKey: "connections", value: 86,
                                 comparison: "gte", threshold: 85)],
                openedAt: at(2 * 86_400), openedOften: 5)
        default:
            return nil
        }
    }
}
#endif
