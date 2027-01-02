#if DEBUG
import Foundation
import Synchronization
import VHContract
import VHNodes
import VHTransport

/// PREVIEW DATA scenes of "Home lab"'s health: `-VHDebugHealth quiet|one|many|inspector|older|resolved|unreachable|loading|run|cleared|
/// failures|failure|failureOlder|vault|restored`.
/// Without it, three findings, of which one is acknowledged and one silenced.
///
/// `inspector` is `one` with the finding open; `older` the same from a server that sends no reasons; `resolved` is `one`,
/// whose finding clears at the next read; `unreachable` answers once and never again; `loading` never answers. `run` is
/// `inspector` with the run of a failed sync open, `cleared` the same finding once it cleared. `failures` is a finding about
/// failed operations, `failure` what one of them leads to and `failureOlder` one the list doesn't have any more. `vault` is a vault whose sync fails,
/// `restored` a server that was restored from a backup older than its buckets.
nonisolated enum HealthScene: String {
    case quiet, one, many, inspector, older, resolved, unreachable, loading, run, cleared, failures, failure, failureOlder, vault, restored, returned

    static let current = UserDefaults.standard.string(forKey: "VHDebugHealth").flatMap(HealthScene.init)

    /// Whether the server has gone on: set by `DebugSnapshot` once the first answers are on screen.
    static let moved = Mutex(false)

    static var hasMoved: Bool { moved.withLock { $0 } }

    /// The stats and findings commands, which the scenes hold up.
    static func isHealth(_ command: WsCommand) -> Bool {
        command.rawValue.hasPrefix("stats.") || command.rawValue.hasPrefix("health.") || command == .trashServerGet
    }

    static func hold(_ command: WsCommand) async throws(WsError) {
        switch current {
        case .loading where isHealth(command): try? await Task.sleep(for: .seconds(600))
        // Nothing at all comes from it.
        case .unreachable where hasMoved, .returned where hasMoved: throw .timeout
        default: break
        }
    }

    /// The classes active in the scene; nil leaves the preview's own three.
    static var active: [String]? {
        switch current {
        case nil: nil
        case .quiet: []
        case .resolved where hasMoved, .cleared where hasMoved: []
        case .one, .inspector, .older, .resolved, .unreachable, .returned, .loading, .run, .cleared: ["system.fuse.error_rate_elevated"]
        case .failures, .failure, .failureOlder: ["system.operations.failed_recent"]
        case .vault: ["system.storage.sync_failing"]
        case .restored: ["system.storage.bucket_ahead"]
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
            if card.id == "system.operations", issues.contains(where: { $0.code == "system.operations.failed_recent" }) {
                card.metrics = card.metrics.map { metric in
                    var metric = metric
                    if metric.key == "failed_24h" { (metric.value, metric.numericValue, metric.tone) = ("3", 3, "warning") }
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

    static let olderFailure = OperationReference(source: "share_upload", id: "5f0c")

    // MARK: What happened around a finding (`health.events.list`)

    static func events(_ ask: Ws.Health.Events.List.Payload?, now: Int64) -> Ws.Health.Events.List.Response {
        typealias Event = WsModel.HealthEvent
        func event(_ kind: String, _ ago: Int64, _ message: String = "", severity: String? = nil, before: String? = nil,
                   class name: String? = nil, title: String? = nil, vault: (Int64, String)? = nil, error: String? = nil, run: Int64? = nil) -> Event {
            .init(kind: kind, at: now - ago, message: message, severity: severity, previousSeverity: before, class: name,
                  subject: name == nil ? nil : "", title: title, evidence: [], subjects: [], version: "1.46.0", previousVersion: "1.45.0",
                  vaultID: vault?.0, vaultName: vault?.1, error: error, runID: run)
        }
        let backup: (Int64, String) = (3, "Offsite Backup (preview)")
        let fuse = ("system.fuse.error_rate_elevated", "Filesystem errors are elevated")
        let slow = "The bucket answered 503 Slow Down five times in a row"
        var events = [
            event(Event.Kind.syncFailed, 7_400, severity: "error", vault: backup, error: slow, run: 897),
            event(Event.Kind.syncFailed, 10_900, severity: "error", vault: backup, error: slow, run: 896),
            event(Event.Kind.findingCleared, 12_300, severity: "warning", class: "system.db.connections_high",
                  title: "The database is running out of connections"),
            event(Event.Kind.findingSeverityChanged, 13_600, severity: "error", before: "warning", class: "system.db.connections_high",
                  title: "The database is running out of connections"),
            event(Event.Kind.findingOpened, 15_660, severity: "warning", class: fuse.0, title: fuse.1),
            event(Event.Kind.configChanged, 16_400, "cooper changed sync.max_parallel from 4 to 16"),
            event(Event.Kind.versionChanged, 17_200),
            event(Event.Kind.findingOpened, 17_900, severity: "warning", class: "system.db.connections_high",
                  title: "The database is running out of connections"),
            event(Event.Kind.findingOpened, 61_000, severity: "warning", class: "system.operations.failed_recent",
                  title: "Operations failed in the last day"),
            event(Event.Kind.serverStarted, 63_200),
        ]
        if hasMoved { events.insert(event(Event.Kind.findingCleared, 5, severity: "warning", class: fuse.0, title: fuse.1), at: 0) }
        if current == .failures { events.removeAll { $0.kind == Event.Kind.configChanged } }
        let since = ask?.since?.wrapped ?? now - 86_400
        return .init(events: events.filter { $0.at >= since }, since: since, until: now, limit: 200, truncated: false,
                     omitted: current == .failures ? [Event.Kind.configChanged] : [])
    }

    private static let more: [WsModel.DashboardOverview.AttentionItem] = [
        .init(code: "system.storage.sync_failing", severity: "error", cardID: "system.storage", title: "Storage Backend",
              message: "Vault Offsite Backup (preview) has failed every recent sync. Changes may not be reaching the upstream storage.",
              href: "/health/storage#storage-backend", metricKey: "vaults"),
        .init(code: "system.storage.bucket_ahead", severity: "error", cardID: "system.storage", title: "Storage Backend",
              message: "The bucket of Offsite Backup (preview) is newer than this server.",
              href: "/health/storage#restored-server", metricKey: "vaults"),
        .init(code: "system.operations.stalled", severity: "error", cardID: "system.operations", title: "Operation Queue",
              message: "3 operations have made no progress for more than 15 minutes.",
              href: "/health/activity#operation-queue", metricKey: "stalled"),
        .init(code: "system.operations.failed_recent", severity: "warning", cardID: "system.operations", title: "Operation Queue",
              message: "3 operation(s) or upload(s) failed in the last 24 hours.",
              href: "/health/activity#operation-queue", metricKey: "failed_24h"),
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
        case "system.operations.failed_recent":
            return FindingWhy(
                evidence: [.init(rule: "operations.failed", label: "Failed operations and uploads", metricKey: "failed_24h",
                                 value: 3, comparison: "gt", threshold: 0, windowSeconds: 86_400)],
                subjects: [
                    .init(kind: "operation", id: "operation", name: "move", detail: "Upstream returned 503 Slow Down", at: at(3_400), recordID: "8812"),
                    .init(kind: "operation", id: "operation", name: "copy", detail: "No space left on the device", at: at(9_900), recordID: "8790"),
                    .init(kind: "operation", id: "share_upload", name: "upload", detail: "The visitor’s connection was lost", at: at(61_000), recordID: olderFailure.id),
                ],
                openedAt: at(61_000), openedOften: 2,
                explanation: .init(meaning: "Something asked of the server was given up. Each one says why.",
                                   causes: ["A bucket refused the request or was too slow.", "The server’s disk is full."],
                                   steps: ["Open the failed operation and read its error."]))
        case "system.storage.sync_failing":
            return FindingWhy(
                evidence: [.init(rule: "sync.failing_runs", label: "Syncs that failed in a row", value: 14, comparison: "gte", threshold: 5)],
                subjects: [.init(kind: "vault", id: "3", name: "Offsite Backup (preview)",
                                 detail: "AccessDenied: the bucket refused the credential", at: at(900))],
                openedAt: at(30 * 3_600), openedOften: 1,
                explanation: .init(meaning: "Files changed here are not in the bucket yet. They are safe on this server.",
                                   causes: ["The credential was changed or lost its rights at the provider."],
                                   steps: ["Check the credential the vault uses.", "Look at the newest run for the provider’s own words."]))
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
