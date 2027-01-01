import Foundation
import Testing
import VHContract
import VHCore
@testable import VHNodes

/// A vault's page (Sources/VHNodes/Health/VaultHealth.swift): what each row says for which readings, and the one line that
/// says how the vault is. The sync reasons are the console's (`status.test.ts`).
@Suite struct VaultHealthTests {
    static let noon = HealthOverviewTests.noon
    static let words = VaultWords(now: noon, calendar: HealthOverviewTests.calendar, locale: HealthOverviewTests.locale)
    static let morning = Int64(noon.timeIntervalSince1970) - 2 * 3_600
    static let cloud = VaultHealth.Subject(id: 3, hasBucket: true, isActive: true, quota: 0)
    static let local = VaultHealth.Subject(id: 1, hasBucket: false, isActive: true, quota: 0)

    // MARK: Samples

    static func sync(_ status: String = "healthy", _ change: (inout WsModel.VaultSyncHealth) -> Void = { _ in }) -> WsModel.VaultSyncHealth {
        var sync = WsModel.VaultSyncHealth(
            vaultID: 3, overallStatus: status, currentState: "idle", syncEnabled: true, syncIntervalSeconds: 900,
            s3BudgetUnlimitedLegacy: false, lastSuccessAt: morning, activeRunCount: 0, pendingRunCount: 0, runningRunCount: 0,
            stalledRunCount: 0, errorCount24h: 0, errorCount7d: 0, failedOps24h: 0, failedOps7d: 0, retryCount24h: 0, retryCount7d: 0,
            conflictCountOpen: 0, conflictCount24h: 0, conflictCount7d: 0, bytesUp24h: 1_000_000_000, bytesDown24h: 200_000_000,
            bytesTotal24h: 1_200_000_000, bytesUp7d: 0, bytesDown7d: 0, bytesTotal7d: 0, avgThroughputBytesPerSec24h: 0,
            peakThroughputBytesPerSec24h: 0, divergenceDetected: false, hashMismatch: false, remoteIndexObjectCount: 0,
            remoteIndexStale: false, checkedAt: morning)
        change(&sync)
        return sync
    }

    static func latest(_ status: String) -> WsModel.SyncEvent {
        .init(id: 9, vaultID: 3, runUUID: "r", timestampBegin: morning, timestampEnd: morning + 60, heartbeatAt: morning, status: status,
              trigger: "schedule", retryAttempt: 0, stallReason: "", errorCode: "", errorMessage: "", numOpsTotal: 0, numFailedOps: 0,
              numConflicts: 0, bytesUp: 0, bytesDown: 0, s3ListRequests: 0, s3HeadRequests: 0, s3GetRequests: 0, s3PutRequests: 0,
              s3CopyRequests: 0, s3DeleteRequests: 0, s3DownloadedBytes: 0, s3EstimatedListRequests: 0, s3EstimatedHeadRequests: 0,
              s3EstimatedGetRequests: 0, s3EstimatedPutRequests: 0, s3EstimatedCopyRequests: 0, s3EstimatedDeleteRequests: 0,
              s3EstimatedBodyDownloadBytes: 0, s3EstimatedUploadBytes: 0, s3RemoteIndexObjects: 0, s3ArchiveDownloadsSkipped: 0,
              s3PriceUnknowns: [], s3PriceBreakdown: [], conflicts: [], throughputs: [], divergenceDetected: false, localStateHash: "",
              remoteStateHash: "", configHash: "")
    }

    static func backend(_ status: String = "healthy", active: Bool = true, quota: Int64 = 0, free: Int64? = nil, ok: Bool? = true,
                        bucket: String? = "b", error: String? = nil) -> WsModel.StorageVaultBackendStats {
        .init(vaultID: 3, vaultName: "V", type: "s3", active: active, allowFsWrite: true, quotaBytes: quota, freeSpaceBytes: free,
              vaultSizeBytes: 148_000_000_000, backendStatus: status, minFreeSpaceOk: ok, bucket: bucket, lastProviderError: error)
    }

    static func base(files: Int64 = 12_400) -> WsModel.VaultStat {
        .init(capacity: .init(capacity: 0, logicalSize: files == 0 ? 0 : 148_000_000_000, physicalSize: 0, freeSpace: 0, cacheSize: 0,
                              fileCount: files, directoryCount: 310, averageFileSize: 0, largestFileSize: 0, topFileExtensions: [:]))
    }

    static func activity(uploads: Int64 = 12, deletes: Int64 = 3, moves: Int64 = 1, last: Int64? = morning) -> WsModel.VaultActivity {
        .init(vaultID: 3, lastActivityAt: last, uploads24h: uploads, uploads7d: 0, deletes24h: deletes, deletes7d: 0, renames24h: 0,
              renames7d: 0, moves24h: moves, moves7d: 0, copies24h: 0, copies7d: 0, restores24h: 0, restores7d: 0, bytesAdded24h: 0,
              bytesRemoved24h: 0, topActiveUsers: [], topTouchedPaths: [], recentActivity: [], checkedAt: morning)
    }

    static func operations(_ status: String = "healthy", failed: Int64 = 0, stalled: Int64 = 0, error: String? = nil) -> WsModel.OperationStats {
        .init(scope: "vault", overallStatus: status, staleThresholdSeconds: 900, pendingOperations: 0, inProgressOperations: 0,
              failedOperations24h: failed, cancelledOperations24h: 0, stalledOperations: stalled, operationsByType: [:],
              operationsByStatus: [:], activeShareUploads: 0, stalledShareUploads: 0, failedShareUploads24h: 0,
              uploadBytesExpectedActive: 0, uploadBytesReceivedActive: 0,
              recentOperationErrors: error.map { [.init(source: "fs", operation: "move", status: "error", target: "", path: "/a", error: $0)] } ?? [],
              checkedAt: morning)
    }

    static func security(_ status: String = "healthy", encryption: String = "encrypted", legacy: Int64 = 0, denied: Int64 = 0)
        -> WsModel.VaultSecurity {
        .init(vaultID: 3, overallStatus: status, encryptionStatus: encryption, currentKeyVersion: 1, trashedKeyVersionsCount: 0,
              fileCount: 10, filesCurrentKeyVersion: 10, filesLegacyKeyVersion: legacy, filesUnknownKeyVersion: 0,
              unauthorizedAccessAttempts24h: denied, rateLimitedAttempts24h: 0, integrityCheckStatus: "not_available", checkedAt: morning)
    }

    static func recovery(_ mode: String = "local_snapshots", failing: Int64 = 0, warnings: [String] = []) -> WsModel.RecoveryStatus {
        .init(vaultID: 3, mode: mode, localVersioning: .init(enabled: true),
              provider: .init(supported: false, unsupportedReason: "", bucketState: "", status: "", enabledByVaulthalla: false, settled: true,
                              retentionMode: "", foreignNoncurrentRules: [], warnings: []),
              snapshots: .init(count: 0, storedBytes: 0, plaintextBytes: 0), versions: .init(count: 0, storedBytes: 0, plaintextBytes: 0),
              backlog: .init(pendingVersions: 0, pendingBytes: 0, failing: failing), retainedKeyVersions: [], warnings: warnings)
    }

    static func shares(_ active: Int64 = 3, open: Int64 = 1) -> WsModel.VaultShareStats {
        .init(vaultID: 3, activeLinks: active, expiredLinks: 0, revokedLinks: 0, linksCreated24h: 0, linksRevoked24h: 0, publicLinks: open,
              emailValidatedLinks: 0, downloads24h: 5, uploads24h: 0, deniedAttempts24h: 0, rateLimitedAttempts24h: 0, failedAttempts24h: 0,
              topLinksByAccess: [], recentShareEvents: [], checkedAt: morning)
    }

    static func pricing(spend: String? = "3.2", projected: String? = "5.1", blocked: Int64 = 0, warnings: Int64 = 0)
        -> WsModel.PriceBudgetDashboardStats {
        .init(activePolicies: 1, blockedSyncs24h: blocked, warningNotifications: warnings, criticalNotifications: 0,
              unacknowledgedNotifications: warnings, pendingOverrides: 0, currentMonthlySpend: spend, projectedMonthlySpend: projected,
              currency: "USD", trends: [], activeNotifications: [], recentOverrides: [])
    }

    static let calm: VaultReadings = {
        var all = VaultReadings()
        (all.base, all.sync, all.storage) = (.value(base()), .value(sync()), .value(backend()))
        (all.activity, all.operations) = (.value(activity()), .value(operations()))
        (all.security, all.recovery) = (.value(security()), .value(recovery()))
        (all.key, all.shares, all.pricing) = (.value(.init(state: .healthy, fact: "Key backed up")), .value(shares()), .value(pricing()))
        return all
    }()

    static func health(_ subject: VaultHealth.Subject = cloud, findings: [HealthFindings.Finding] = [], reachable: Bool = true,
                       syncing: String? = nil, _ change: (inout VaultReadings) -> Void = { _ in }) -> VaultHealth {
        var readings = calm
        change(&readings)
        return VaultHealth(subject, readings, findings: HealthOverviewTests.findings(findings), syncing: syncing, reachable: reachable,
                           updatedAt: noon, words: words)
    }

    static func finding(_ code: String, _ severity: String = "error", state: String = "active", vaults: [(Int64, String?)] = [(3, nil)])
        -> HealthFindings.Finding {
        var finding = HealthOverviewTests.finding(code, severity, "Two vaults have failed every recent sync.", state: state, card: "system.storage")
        finding.why.subjects = vaults.map { .init(kind: "vault", id: String($0.0), detail: $0.1) }
        return finding
    }

    // MARK: Rows

    /// Worth: a calm vault says one telling thing a row, and that all is well.
    @Test func aCalmVaultHasAFactAFigureAndAStateInEveryRow() {
        let health = Self.health()
        #expect(health.headline == .init(state: .healthy, title: "All is well"))
        #expect(health.rows.map(\.check) == VaultCheck.allCases)
        #expect(health.rows.allSatisfy { $0.state == .healthy && $0.reasons.isEmpty })
        #expect(health.rows.map(\.fact) == ["Last success 10:00\u{202F}AM", "12,400 files in 310 folders", "12 uploads, 3 deletes",
                                            "Encrypted, key backed up", "3 active links, 1 public", "$3.20 spent this month"])
        #expect(health.rows.map(\.figure) == ["1.2 GB in 24 hours", "148 GB", "16 changes in 24 hours", "Local snapshots",
                                              "5 downloads in 24 hours", "$5.10 projected"])
    }

    /// Worth: the console and Desktop give the same reason for the same status.
    @Test(arguments: [
        ("stalled", "A run gives no sign of life"),
        ("stalled|over", "The last run succeeded. An earlier one never said that it ended."),
        ("stalled|over|2", "The last run succeeded. 2 earlier runs that stopped are still on record."),
        ("error|said", "AccessDenied: no"),
        ("error|budget", "It reached this vault’s limit of GET requests in one run"),
        ("error|ops", "4 sync operations failed in 24 hours"),
        ("error", "The last run failed"),
        ("diverged", "The vault and its bucket don’t hold the same files"),
        ("warning|conflicts", "2 conflicts to decide about"),
        ("warning|day", "1 run failed in 24 hours, the last one succeeded"),
        ("warning|week", "3 runs failed in 7 days, the last one succeeded"),
        ("warning|stale", "What is known of the bucket is older than it may be"),
        ("warning|unlimited", "No limit is set under Request guardrails, so a run may send any number of requests"),
        ("warning|retries", "1 retry in 24 hours"),
        ("warning", "The server marked it, without saying why"),
    ]) func aSyncSaysWhyItIsInItsState(_ case: String, _ expected: String) {
        let parts = Set(`case`.split(separator: "|").map(String.init))
        let status = ["stalled", "error", "diverged", "warning"].first(where: parts.contains)!
        let row = Self.health { $0.sync = .value(Self.sync(status) {
            $0.latestEvent = Self.latest(parts.contains("over") ? "success" : "error")
            if parts.contains("2") { $0.stalledRunCount = 2 }
            if parts.contains("said") { $0.lastErrorMessage = "accessDenied: no" }
            if parts.contains("budget") { $0.lastErrorMessage = "S3 request budget exceeded for GET" }
            if parts.contains("ops") { $0.failedOps24h = 4 }
            if parts.contains("conflicts") { $0.conflictCountOpen = 2 }
            if parts.contains("day") { ($0.errorCount24h, $0.errorCount7d) = (1, 3) }
            if parts.contains("week") { $0.errorCount7d = 3 }
            $0.remoteIndexStale = parts.contains("stale")
            $0.s3BudgetUnlimitedLegacy = parts.contains("unlimited")
            if parts.contains("retries") { $0.retryCount24h = 1 }
        }) }.row(.sync)
        #expect(row?.fact == expected)
        #expect(row?.state == (status == "warning" ? .warning : .critical))
    }

    /// Worth: what isn't wrong isn't called wrong: no bucket, sync turned off, no run yet, a run under way.
    @Test func aQuietSyncIsIdleOrSaysWhatItDoes() {
        let none = Self.health(Self.local) { $0.sync = .hidden(denied: false) }.row(.sync)
        #expect(none == .init(check: .sync, state: .idle, fact: "No bucket. Its files are on this server only"))
        let off = Self.health { $0.sync = .value(Self.sync { $0.syncEnabled = false }) }.row(.sync)
        #expect(off == .init(check: .sync, state: .idle, fact: "Sync is off", figure: "Last success 10:00\u{202F}AM"))
        let new = Self.health { $0.sync = .value(Self.sync("unknown") { $0.lastSuccessAt = nil }) }
        #expect(new.row(.sync)?.state == .idle)
        #expect(new.headline?.title == "All is well")
        #expect(Self.health { $0.sync = .value(Self.sync("syncing")) }.row(.sync)?.fact == "Syncing now")
        #expect(Self.health(syncing: "40 min left") { $0.sync = .value(Self.sync("syncing")) }.row(.sync)?.fact == "40 min left")
    }

    @Test func storageSaysWhatIsShortOrHowFullItIs() {
        func row(_ backend: WsModel.StorageVaultBackendStats, files: Int64 = 9) -> VaultCheckRow? {
            Self.health { ($0.storage, $0.base) = (.value(backend), .value(Self.base(files: files))) }.row(.storage)
        }
        #expect(row(Self.backend(quota: 200_000_000_000))?.fact == "74% of its 200 GB quota")
        #expect(row(Self.backend(), files: 0)?.fact == "No files yet")
        #expect(row(Self.backend("degraded", quota: 200_000_000_000, free: 0, ok: false))?.fact
            == "Its quota of 200 GB is as good as used up")
        #expect(row(Self.backend("degraded", free: 400_000_000, ok: false))?.fact == "400 MB free on its disk, below the minimum")
        #expect(row(Self.backend("degraded", bucket: nil))?.fact == "No bucket is set")
        #expect(row(Self.backend("error"))?.state == .critical)
        #expect(row(Self.backend("error"))?.fact == "Its storage isn’t running on the server")
        // Turned off by somebody: the server calls that degraded, a person calls it off.
        #expect(row(Self.backend("degraded", active: false))?.state == .idle)
    }

    @Test func activityLeadsWithWhatFailed() {
        func row(_ activity: WsModel.VaultActivity, _ operations: WsModel.OperationStats) -> VaultCheckRow? {
            Self.health { ($0.activity, $0.operations) = (.value(activity), .value(operations)) }.row(.activity)
        }
        let failed = row(Self.activity(), Self.operations("critical", failed: 2, stalled: 1, error: "no space"))
        #expect(failed?.reasons.map(\.text) == ["1 operation has not moved for 15 min.", "2 operations failed in 24 hours."])
        #expect(failed?.reasons.last?.advice == "The latest: no space")
        #expect(failed?.figure == "16 changes in 24 hours")
        let quiet = row(Self.activity(uploads: 0, deletes: 0, moves: 0), Self.operations())
        #expect(quiet?.state == .idle)
        #expect(quiet?.fact == "Last activity 10:00\u{202F}AM")
        #expect(row(Self.activity(uploads: 0, deletes: 0, moves: 0, last: nil), Self.operations())?.fact == "Nothing recorded yet")
        #expect(Self.health { $0.activity = .none }.row(.activity)?.fact == "Nothing recorded yet")
        #expect(Self.health { $0.activity = .hidden(denied: true) }.row(.activity)?.fact == "Nothing is running")
    }

    /// Worth: the worst of three readings leads, whichever it came from, and every reason is kept.
    @Test func protectionLeadsWithTheWorst() {
        let row = Self.health {
            $0.key = .value(.init(state: .critical, fact: "Key unavailable"))
            $0.security = .value(Self.security("warning", encryption: "mixed", legacy: 4, denied: 1))
            $0.recovery = .value(Self.recovery(failing: 2, warnings: ["The bucket deletes old versions."]))
        }.row(.protection)
        #expect(row?.state == .critical)
        #expect(row?.reasons.map(\.text) == [
            "Key unavailable", "Share links refused 1 request in 24 hours.", "4 files still use an older key.",
            "The bucket deletes old versions.", "2 versions can’t be written to the recovery store.",
        ])
        #expect(Self.health { $0.recovery = .value(Self.recovery("off")) }.row(.protection)?.state == .healthy)
        #expect(Self.health { $0.recovery = .value(Self.recovery("off")) }.row(.protection)?.figure == "Recovery off")
    }

    /// Worth: no price, no row; a blocked sync is the cost's own trouble.
    @Test func costShowsOnlyWhereThereIsAPriceOrAnAlert() {
        #expect(Self.health { $0.pricing = .value(Self.pricing(spend: nil)) }.row(.cost) == nil)
        #expect(Self.health { $0.pricing = .loading }.row(.cost) == nil)
        let blocked = Self.health { $0.pricing = .value(Self.pricing(blocked: 2, warnings: 1)) }.row(.cost)
        #expect(blocked?.state == .critical)
        #expect(blocked?.fact == "Budgets blocked 2 syncs in the last 24 hours")
        #expect(blocked?.reasons.count == 2)
        #expect(CostText.money("0.00042", "usd", locale: HealthOverviewTests.locale) == "$0.000420")
        #expect(CostText.money(nil, "USD") == nil)
    }

    // MARK: What isn't there

    /// Worth: what this role may not see, and what an older server lacks, is left out without a word; a failed read says so.
    @Test func whatIsNotForThisViewerIsLeftOutQuietly() {
        let part = Self.health {
            ($0.sync, $0.shares, $0.pricing) = (.hidden(denied: true), .hidden(denied: false), .hidden(denied: true))
        }
        #expect(part.rows.map(\.check) == [.storage, .activity, .protection])
        #expect(part.headline?.title == "All is well")
        #expect(!part.isDenied)
        #expect(Self.health { $0.storage = .hidden(denied: true) }.row(.storage)?.fact == "12,400 files in 310 folders")

        var nothing = VaultReadings()
        (nothing.base, nothing.sync, nothing.storage, nothing.activity) = (.hidden(denied: true), .hidden(denied: true), .hidden(denied: true), .hidden(denied: true))
        (nothing.operations, nothing.security, nothing.recovery) = (.hidden(denied: true), .hidden(denied: true), .hidden(denied: true))
        (nothing.key, nothing.shares, nothing.pricing) = (.hidden(denied: true), .hidden(denied: true), .hidden(denied: true))
        let denied = VaultHealth(Self.local, nothing, words: Self.words)
        #expect(denied.isDenied && denied.rows.isEmpty && denied.headline == nil)

        let failed = Self.health { $0.shares = .failed("Timed out.") }
        #expect(failed.row(.shares)?.hasFailed == true)
        #expect(failed.row(.shares)?.state == .unknown)
        #expect(failed.headline?.title == "1 check can’t report")
    }

    /// Worth: nothing is claimed before it is known, but trouble is told as soon as it is.
    @Test func loadingPromisesNothing() {
        let loading = VaultHealth(Self.cloud, VaultReadings(), words: Self.words)
        #expect(loading.headline == nil)
        #expect(loading.rows.map(\.check) == [.sync, .storage, .activity, .protection, .shares])
        #expect(loading.rows.allSatisfy { $0.state == nil })
        var early = VaultReadings()
        early.sync = .value(Self.sync("error"))
        #expect(VaultHealth(Self.cloud, early, words: Self.words).headline?.title == "Sync needs attention")
    }

    @Test func withoutAnswersTheLastReadingsStandAndNothingIsClaimed() {
        let gone = Self.health(reachable: false)
        #expect(gone.headline == .unreachable(last: Self.noon, now: Self.noon))
        #expect(gone.rows.allSatisfy { $0.state == .unknown })
        #expect(gone.row(.storage)?.figure == "148 GB")
        #expect(Self.health(reachable: false) { $0.shares = .loading }.row(.shares)?.fact == "Not read yet")
    }

    // MARK: The one line

    @Test func theHeadlineCountsWhatIsNew() {
        let one = Self.health { $0.sync = .value(Self.sync("error") { $0.lastErrorMessage = "gone" }) }
        #expect(one.headline == .init(state: .critical, title: "Sync needs attention", detail: "Gone"))
        // The finding says it above the rows: one thing, not two, and not twice.
        let named = Self.health(findings: [Self.finding("system.storage.sync_failing")]) { $0.sync = .value(Self.sync("error")) }
        #expect(named.headline == .init(state: .critical, title: "Sync needs attention"))
        let two = Self.health(findings: [Self.finding("system.storage.sync_failing")]) {
            ($0.sync, $0.operations) = (.value(Self.sync("error")), .value(Self.operations("warning", failed: 1)))
        }
        #expect(two.headline == .init(state: .critical, title: "2 things need attention"))
        let seen = Self.health(findings: [Self.finding("system.storage.sync_failing", state: "acknowledged")]) { $0.sync = .value(Self.sync("error")) }
        #expect(seen.headline == .init(state: .critical, title: "Nothing new", detail: "1 problem still open, already seen"))
        let off = VaultHealth(.init(id: 3, hasBucket: true, isActive: false, quota: 0), Self.calm, words: Self.words)
        #expect(off.headline == .init(state: .idle, title: "This vault is inactive"))
    }

    /// Worth: a finding marks its row even when the row's own reading is fine, and another vault's finding is not shown here.
    @Test func findingsBelongToTheVaultTheyName() {
        let all = HealthOverviewTests.findings([
            Self.finding("system.storage.sync_failing", vaults: [(2, "other"), (3, "AccessDenied")]),
            Self.finding("system.storage.sync_stalling", "warning", vaults: [(2, nil)]),
        ])
        let own = all.about(vault: 3)
        #expect(own.findings.map(\.message) == ["AccessDenied"])
        #expect(all.about(vault: 1).findings.isEmpty)
        let row = Self.health(findings: own.findings).row(.sync)
        #expect(row?.state == .critical)
        #expect(row?.fact == "AccessDenied")
    }
}

/// What a vault's page asks a node, and how often.
@MainActor @Suite(.timeLimit(.minutes(1))) struct VaultReaderTests {
    private static let commands = ["stats.vault", "stats.vault.sync", "stats.vault.storage", "stats.vault.activity", "stats.vault.operations",
                                   "stats.vault.security", "stats.vault.shares", "stats.vault.pricing", "stats.vault.trends",
                                   "vault.recovery.status", "storage.vault.remove.plan"]

    private func observe(_ node: ScriptedNode, _ subject: VaultHealth.Subject, clock: SteppedClock = .init(), until command: String,
                         _ body: (VaultReader) async throws -> Void) async throws {
        let reader = VaultReader(NodeQueries(transport: node, clock: clock), subject)
        let observing = Task { await reader.observe() }
        defer { observing.cancel() }
        #expect(await node.received(command, count: 1).wait())
        try await body(reader)
    }

    /// Worth: a local vault's sync and prices aren't asked for, and a role that may see nothing gets a page that says so.
    @Test func aRefusedRoleSeesNothingAndALocalVaultIsNotAskedAboutABucket() async throws {
        let node = ScriptedNode()
        for command in Self.commands { node.answer(command) { _ in .refuse("Permission denied", code: "denied") } }
        try await observe(node, VaultHealthTests.local, until: "stats.vault.trends") { reader in
            try await waitUntil("every read was refused") { reader.readings().isDenied }
            #expect(VaultHealth(VaultHealthTests.local, reader.readings()).isDenied)
            #expect(reader.isReachable)
            #expect(node.count(of: "stats.vault.sync") == 0)
            #expect(node.count(of: "stats.vault.pricing") == 0)
        }
    }

    /// Worth: an older server's refusal reads as "not there", and each vault's storage is picked out of the answer by its id.
    @Test func answersBecomeReadings() async throws {
        let node = ScriptedNode()
        for command in Self.commands { node.answer(command) { _ in .refuse("Unknown command: \(command)", code: "unknown_command") } }
        node.answer("stats.vault.storage") { _ in .ok(["stats": FleetSamples.json(FleetSamples.storage([(1, 9, 0, true), (3, 148, 0, true)]))]) }
        node.answer("stats.vault.shares") { _ in .ok(["stats": .null]) }
        node.answer("stats.vault.activity") { _ in .ok(["stats": FleetSamples.json(VaultHealthTests.activity())]) }
        try await observe(node, VaultHealthTests.cloud, until: "stats.vault.sync") { reader in
            try await waitUntil("the reads settled") {
                let now = reader.readings()
                return now.storage.value != nil && now.activity.value != nil && now.shares == .none && now.sync == .hidden(denied: false)
            }
            #expect(reader.readings().storage.value?.vaultSizeBytes == 148)
            #expect(reader.findings == nil)
        }
    }
}
