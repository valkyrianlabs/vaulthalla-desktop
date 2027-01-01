import Foundation
import Testing
import VHContract
import VHCore
@testable import VHNodes

/// What a health page says about its own check, its trends and what happened beside them, and the figures in the detail of a
/// vault's row (Sources/VHNodes/Health).
@Suite struct HealthPagesTests {
    static let noon = HealthOverviewTests.noon
    static let now = Int64(noon.timeIntervalSince1970)
    typealias Overview = HealthOverviewTests

    // MARK: What failed

    static func operations(failed: Int64 = 0, uploads: Int64 = 0, cancelled: Int64 = 0, _ recent: [(String, Int64)]) -> WsModel.OperationStats {
        .init(scope: "system", overallStatus: "healthy", staleThresholdSeconds: 900, pendingOperations: 0, inProgressOperations: 0,
              failedOperations24h: failed, cancelledOperations24h: cancelled, stalledOperations: 0, operationsByType: [:],
              operationsByStatus: [:], activeShareUploads: 0, stalledShareUploads: 0, failedShareUploads24h: uploads,
              uploadBytesExpectedActive: 0, uploadBytesReceivedActive: 0,
              recentOperationErrors: recent.map {
                  .init(source: "operation", operation: "move", status: $0.0, target: "", path: "/a", occurredAt: now - $0.1)
              }, checkedAt: now)
    }

    /// Worth: the page never says that nothing failed above a number of failures: the server's list also has cancelled and old ones.
    @Test func bothLinesOfActivityCountTheSameFailures() {
        func say(_ counted: Int64?, _ stats: WsModel.OperationStats) -> String {
            FailedOperations.summary(counted: counted, stats) { "\((Self.now - $0) / 60) min ago" }
        }
        let listed = Self.operations(cancelled: 1, [("cancelled", 3_420), ("error", 190_000), ("error", 197_000)])
        #expect(say(0, listed) == "Nothing failed in 24 hours, 1 cancelled")
        #expect(Overview.rows()[.operations]?.fact == "Nothing failed in 24 hours")
        // The page's count stands, also when the queue was read a moment later.
        #expect(say(2, Self.operations(failed: 3, [("cancelled", 60), ("error", 600)])) == "2 failed in 24 hours, the last 10 min ago")
        #expect(say(nil, Self.operations(failed: 1, uploads: 2, [("failed", 1_200)])) == "3 failed in 24 hours, the last 20 min ago")
        #expect(say(0, Self.operations([])) == "Nothing failed in 24 hours")
    }

    // MARK: The header of a page

    static func mark(_ check: HealthCheck, also: [HealthCheck] = [], _ findings: [HealthFindings.Finding],
                     _ cards: [WsModel.DashboardCardSummary] = Overview.quiet) -> HealthPageMark {
        HealthPageMark(check, also: also, rows: HealthCheck.allCases.compactMap { Overview.rows(cards, findings)[$0] }, findings: findings)
    }

    @Test func aPageSpeaksOfItsOwnCheckOnly() {
        let findings = [Overview.finding("system.fuse.errors"), Overview.finding("system.storage.sync_failing", "error"),
                        Overview.finding("system.storage.low_disk"), Overview.finding("system.fs_cache.low", state: "acknowledged")]
        let runtime = Self.mark(.runtime, findings)
        #expect(runtime.attention.isEmpty && runtime.state == .healthy)
        let files = Self.mark(.filesystem, findings)
        #expect(files.warnings == 1 && files.errors == 0 && files.state == .warning)
        // A failing sync is the storage page's too, and stands first.
        let storage = Self.mark(.storage, also: [.sync], findings)
        #expect(storage.attention.map(\.findingClass) == ["system.storage.sync_failing", "system.storage.low_disk"])
        #expect(storage.errors == 1 && storage.warnings == 1 && storage.state == .critical)
        // Seen by somebody: nothing to count, and still no healthy page.
        let seen = Self.mark(.filesystem, [findings[3]])
        #expect(seen.attention.isEmpty && seen.state == .warning)
    }

    /// Worth: what PostgreSQL does is shown and never judged; only what the server itself raises is.
    @Test func theDatabaseNeverWarnsByItself() {
        for severity in ["warning", "error"] {
            let cards = Overview.with(Overview.card("system.db", severity, [Overview.metric("connections", "99", 99), Overview.metric("cache_hit", "3.0%", 0.03)]))
            #expect(Overview.rows(cards)[.database]?.state == .healthy)
            #expect(Overview.rows(cards)[.database]?.fact == "3.0% of reads came from cache")
            let mark = Self.mark(.database, [], cards)
            #expect(mark.attention.isEmpty && mark.state == nil)
        }
        let finding = Overview.finding("system.db.disconnected", "error", "Database connection is unavailable.")
        #expect(Overview.rows(Overview.quiet, [finding])[.database]?.state == .critical)
        #expect(Self.mark(.database, [finding]).errors == 1)
        #expect(Overview.rows(Overview.with(Overview.card("system.db", "unknown", reason: "No answer")))[.database]?.state == .unknown)
    }

    @Test func aRestoredServerIsAskedAboutInItsWebConsole() {
        #expect(Overview.finding("system.storage.bucket_ahead", "error").isBucketAhead)
        #expect(!Overview.finding("system.storage.bucket_stopped", "error").isBucketAhead)
        var node = NodeProtocol(state: .legacy, version: nil)
        #expect(node.restoredServerPage == nil)
        node.consoleURL = URL(string: "https://vault.example.com")
        #expect(node.restoredServerPage?.absoluteString == "https://vault.example.com/health/storage#restored-server")
    }

    // MARK: Trends

    @Test func aGapInTheDataIsAGapInTheLine() {
        var trend = Overview.trend("x", "count", [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
        trend.points.removeAll { [4, 5, 6, 8, 9, 10].contains(Int($0.value)) }
        let strokes = trend.strokes
        #expect(strokes.map { $0.points.map(\.value) } == [[1, 2, 3], [7], [11, 12]])
        #expect(strokes.map(\.isDot) == [false, true, false])
        #expect(Set(strokes.map(\.id)).count == 3)
        #expect(Overview.trend("operations_failed", "count", [0, 1]).strokes.isEmpty)

        // Where there is no line there is no value either, only beside one.
        func value(_ minutes: Double) -> Double? { trend.value(at: Self.noon.addingTimeInterval(minutes * 60)) }
        #expect(value(7) == 2 && value(11) == 3)
        #expect(value(20) == nil)
        #expect(value(31) == 7)
        #expect(value(200) == nil)
        #expect(Overview.trend("x", "count", []).value(at: Self.noon) == nil)
    }

    @Test func theLaneHasWhatHappenedToTheServerAndNotItsFindings() {
        typealias Drill = HealthDrilldownTests
        let window = Self.noon.addingTimeInterval(-86_400)...Self.noon
        let answer = Drill.answer([
            Drill.event("server_started", -30), Drill.event("config_changed", 600), Drill.event("finding_opened", 700, class: "system.db.high", "High", severity: "warning"),
            Drill.event("sync_failed", 900, vault: 3, run: 8), Drill.event("sync_failed", 1_800, vault: 3, run: 7),
            Drill.event("version_changed", 7_200), Drill.event("something_new", 7_300), Drill.event("server_started", 90_000),
        ], truncated: true, omitted: ["config_changed"])
        let events = TrendEvents(answer, in: window)
        #expect(events.moments.map(\.kind) == [.started, .configured, .syncFailed, .syncFailed, .updated])
        #expect(events.rows.map(\.title) == ["The server started", "config_changed 600", "2 syncs of V3 failed", "The server started with version 1.46.0"])
        #expect(events.omitsConfiguration)
        #expect(events.startsAt == Self.noon.addingTimeInterval(-90_000))

        func at(_ ago: Double) -> HealthMoment.Kind? {
            TrendEvents.moment(at: Self.noon.addingTimeInterval(-ago), of: events.moments, in: window)?.kind
        }
        #expect(at(7_000) == .updated && at(20_000) == nil)
    }

    /// Worth: each answer is written to the audit trail, so the same look asks once.
    @Test func whatHappenedIsAskedForOnceAnHour() {
        let asked = TrendEvents.request(hours: 24, asked: Self.noon.addingTimeInterval(60))
        #expect(asked == TrendEvents.request(hours: 24, asked: Self.noon.addingTimeInterval(3_500)))
        #expect(asked.since == .value(Self.now - 86_400) && asked.until == nil)
        #expect(asked != TrendEvents.request(hours: 168, asked: Self.noon))
    }

    // MARK: A vault's figures

    static let words = VaultHealthTests.words

    static func read<T: Decodable>(_ json: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(json.utf8)) }

    static func lines(_ figures: [VaultFigure]) -> [String] { figures.map { "\($0.term): \($0.value)" } }

    static func backup(_ change: String = "") throws -> [String] {
        var fields: [String: String] = [
            "vault_id": "3", "backup_policy_present": "true", "backup_enabled": "true", "backup_status": "\"idle\"",
            "backup_interval_seconds": "900", "retention_seconds": "null", "last_backup_at": "\(now - 7_200)",
            "last_success_at": "\(now - 7_200)", "last_success_age_seconds": "7200", "next_expected_backup_at": "\(now + 900)",
            "backup_stale": "false", "missed_backup_count_estimate": "0", "retry_count": "0", "last_error": "null",
            "recovery_readiness": "\"ready\"", "time_since_last_verified_good_state": "7200", "checked_at": "\(now)",
        ]
        for part in change.split(separator: ",") {
            let pair = part.split(separator: "=").map(String.init)
            fields[pair[0]] = pair[1]
        }
        let json = "{\"stats\":{" + fields.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}}"
        let answer: Ws.Stats.Vault.Recovery.Response = try read(json)
        return lines(words.backupFigures(try #require(answer.stats)))
    }

    @Test func theBackupSaysWhenTheNextIsDue() throws {
        #expect(try Self.backup() == ["Scheduled backup: Every 15 min", "Last backup: 10:00\u{202F}AM", "Next due: 12:15\u{202F}PM"])
        #expect(try Self.backup("next_expected_backup_at=\(Self.now - 3_600),missed_backup_count_estimate=5").suffix(2)
            == ["Next due: Overdue since 11:00\u{202F}AM", "Missed: About 5 backups"])
        #expect(try Self.backup("last_success_at=null,next_expected_backup_at=null") == ["Scheduled backup: Every 15 min", "Last backup: None yet"])
        #expect(try Self.backup("backup_enabled=false") == ["Scheduled backup: Switched off", "Last backup: 10:00\u{202F}AM"])
        #expect(try Self.backup("backup_policy_present=false") == ["Scheduled backup: Not set up"])
    }

    @Test func olderKeysAndTheIntegrityCheckAreTold() {
        var security = VaultHealthTests.security(legacy: 3)
        #expect(Self.lines(Self.words.encryptionFigures(security)) == ["On older keys: 3 of 10 files", "Integrity check: Not measured by this server"])
        (security.filesLegacyKeyVersion, security.integrityCheckStatus) = (0, "mismatch_found")
        (security.lastIntegrityCheckAt, security.checksumMismatchCount) = (Self.now - 3_600, 1)
        #expect(Self.lines(Self.words.encryptionFigures(security))
            == ["On older keys: None", "Integrity check: Mismatch found, 11:00\u{202F}AM, 1 file doesn’t match"])
    }

    @Test func aSyncTellsItsQueueErrorsAndRetries() {
        #expect(Self.lines(Self.words.syncFigures(VaultHealthTests.sync()))
            == ["Queue: Empty", "Failed runs: 0 in 24 hours", "Failed operations: 0 in 24 hours", "Retries: 0 in 24 hours"])
        let busy = VaultHealthTests.sync("error") {
            ($0.runningRunCount, $0.pendingRunCount, $0.errorCount24h, $0.errorCount7d, $0.failedOps24h, $0.retryCount24h) = (1, 2, 4, 9, 1_200, 7)
        }
        #expect(Self.lines(Self.words.syncFigures(busy)) == ["Queue: 1 running, 2 waiting", "Failed runs: 4 in 24 hours, 9 in 7 days",
                                                            "Failed operations: 1,200 in 24 hours", "Retries: 7 in 24 hours"])
    }

    @Test func theBackendTellsItsSpaceAndPace() {
        var backend = VaultHealthTests.backend(free: 508_000_000_000)
        (backend.providerLatencyAvgMs, backend.providerLatencyMaxMs) = (84.4, 1_310)
        (backend.providerErrorsTotal, backend.providerOpsTotal) = (3, 18_402)
        #expect(Self.lines(Self.words.storageFigures(backend)) == ["Free: 508 GB", "Bucket latency: 84 ms on average, at most 1,310 ms",
                                                                  "Bucket errors: 3 of 18,402 requests"])
        // A disk has no latency to tell, and what wasn't measured is no zero.
        #expect(Self.lines(Self.words.storageFigures(VaultHealthTests.backend(free: 5_000_000_000, ok: false))) == ["Free: 5 GB, below the minimum"])
    }

    @Test func whatIsKeptAndWhatABudgetBlockedIsCounted() {
        var kept = WsModel.RetentionStats(
            scope: "vault", cleanupStatus: "healthy", trashRetentionDays: 30, syncEventRetentionDays: 14, syncEventMaxEntries: 0,
            auditLogRetentionDays: 365, cacheExpiryDays: 30, cacheMaxSizeBytes: 0, trashedFilesCount: 41, trashedBytesTotal: 2_300_000_000,
            trashedFilesPastRetentionCount: 1, trashedBytesPastRetention: 5, syncEventsTotal: 840, syncEventsPastRetentionCount: 0,
            auditLogEntriesTotal: 1, auditLogEntriesPastRetentionCount: 2, shareAccessEventsTotal: 0, cacheEntriesTotal: 9,
            cacheBytesTotal: 1_000_000, cacheEvictionCandidates: 0, cacheEntriesExpired: 0, checkedAt: Self.now)
        #expect(Self.lines(Self.words.retentionFigures(kept)) == [
            "In trash: 41 files, 2.3 GB, 1 past its time", "Trash is kept: 30 days", "Cached files: 9, 1 MB",
            "Sync history: 840 entries, kept 14 days", "Audit trail: 1 entry, kept 365 days, 2 past their time"])
        (kept.trashedFilesCount, kept.trashKeepSeconds) = (0, 86_400)
        #expect(Self.lines(Self.words.retentionFigures(kept)).prefix(2) == ["In trash: Empty", "Trash is kept: 1 d"])

        #expect(Self.lines(Self.words.costFigures(VaultHealthTests.pricing())) == ["Budgets: 1", "Blocked syncs: 0 in 24 hours", "Budget alerts: None"])
        #expect(Self.lines(Self.words.costFigures(VaultHealthTests.pricing(blocked: 4, warnings: 2))).suffix(2)
            == ["Blocked syncs: 4 in 24 hours", "Budget alerts: 2 warnings"])
    }
}
