import Foundation
import Testing
import VHContract
import VHCore
@testable import VHNodes

/// The Health overview's rules (Sources/VHNodes/Health): which row says what, what stands open and what is folded, and
/// what a finding's reasons read as. The same cases as the console's `checks.test.ts`, `evidence.test.ts` and
/// `trends.test.ts`.
@Suite struct HealthOverviewTests {
    static let locale = Locale(identifier: "en_US")
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
    static let noon = Date(timeIntervalSince1970: 1_790_856_000)  // 2026-10-01 12:00 UTC

    // MARK: Samples

    static func metric(_ key: String, _ value: String, _ number: Double? = nil, unit: String? = nil)
        -> WsModel.DashboardMetricSummary {
        .init(key: key, label: key, value: value, unit: unit, tone: "healthy", numericValue: number)
    }

    static func card(_ id: String, _ severity: String = "healthy", _ metrics: [WsModel.DashboardMetricSummary] = [],
                     reason: String? = nil) -> WsModel.DashboardCardSummary {
        .init(id: id, sectionID: "s", title: id, description: "", href: "", variant: "tiles", size: "2x1",
              severity: severity, available: reason == nil, unavailableReason: reason, summary: "", metrics: metrics,
              series: [], warnings: [], errors: [], checkedAt: 1)
    }

    static let quiet = [
        card("system.health", "healthy", [metric("services", "37/37")]),
        card("system.connections", "healthy", [metric("sessions", "6", 6)]),
        card("system.trends", "info"),
        card("system.fuse", "info", [metric("ops", "0", 0), metric("alertable_errors", "0", 0)]),
        card("system.fs_cache", "healthy", [metric("requests", "5", 5)]),
        card("system.http_cache", "info", [metric("requests", "0", 0)]),
        card("system.storage", "healthy", [metric("vaults", "13", 13), metric("s3", "9", 9)]),
        card("system.retention"),
        card("system.db", "healthy", [metric("connections", "10", 10), metric("max_connections", "100", 100),
                                      metric("cache_hit", "41.0%", 0.41)]),
        card("system.operations", "healthy", [metric("failed_24h", "0", 0), metric("in_progress", "0", 0),
                                              metric("pending", "0", 0)]),
        card("system.pricing_budget", "info", [metric("active_policies", "0", 0)]),
    ]

    static func rows(_ cards: [WsModel.DashboardCardSummary] = quiet, _ findings: [HealthFindings.Finding] = [],
                     disk: WsModel.TrashServer.Disk? = nil, reachable: Bool = true) -> [HealthCheck: HealthCheckRow] {
        var overview = FleetSamples.overview(status: "healthy")
        overview.cards = cards
        let rows = HealthCheckRow.rows(overview, .init(findings: findings, disk: disk), reachable: reachable)
        #expect(rows.map(\.check) == HealthCheck.allCases)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.check, $0) })
    }

    static func finding(_ code: String, _ severity: String = "warning", _ message: String = "m", state: String = "active",
                        card: String? = nil, openedAt: Date? = nil) -> HealthFindings.Finding {
        var raw = HealthFindingsTests.finding(code, severity, card: card ?? code.split(separator: ".").prefix(2).joined(separator: "."),
                                              state: state)
        raw.message = message
        return .init(raw, why: FindingWhy(openedAt: openedAt))
    }

    static func findings(_ items: [HealthFindings.Finding]) -> HealthFindings {
        var all = HealthFindings(HealthFindingsTests.findings([]))
        all.findings = items
        return all
    }

    /// Any one card of the quiet server replaced.
    static func with(_ card: WsModel.DashboardCardSummary) -> [WsModel.DashboardCardSummary] {
        quiet.map { $0.id == card.id ? card : $0 }
    }

    // MARK: Rows

    @Test func aQuietServerHasAFactAndAStateInEveryRowAndInfoIsNeverUnknown() {
        let rows = Self.rows()
        #expect(HealthCheck.allCases.map { rows[$0]!.state } == [.healthy, .idle, .healthy, .healthy, .healthy, .healthy, .idle])
        #expect(rows[.runtime]?.fact == "37 of 37 services running")
        #expect(rows[.runtime]?.figure == "6 sessions")
        #expect(rows[.filesystem]?.fact == "No traffic since the server started")
        #expect(rows[.storage]?.fact == "13 vaults")
        #expect(rows[.database]?.figure == "10 of 100 connections")
        #expect(rows[.operations]?.fact == "Nothing failed in 24 hours")
        #expect(rows[.operations]?.figure == "Queue idle")
        #expect(rows[.sync]?.fact == "9 vaults with a bucket, none failing")
        #expect(rows[.cost]?.fact == "No budget is set")
    }

    @Test func aLowCacheHitIsShownAndNeverWarns() {
        let row = Self.rows()[.database]
        #expect(row?.fact == "41.0% of reads came from cache")
        #expect(row?.state == .healthy)
    }

    @Test func theDiskLeadsStorageOnceItIsKnown() {
        let disk = WsModel.TrashServer.Disk(sizeBytes: 1_000_000_000_000, usedBytes: 492_000_000_000,
                                            freeBytes: 508_000_000_000, lowBelowBytes: 0, keptFreeBytes: 0, full: false,
                                            warning: "", low: false)
        let row = Self.rows(disk: disk)[.storage]
        #expect(row?.fact == "\(ByteSize.text(508_000_000_000)) free of 1 TB")
        #expect(row?.figure == "13 vaults")
    }

    @Test func aRowLeadsWithItsWorstFinding() {
        let row = Self.rows(Self.quiet, [Self.finding("system.fuse.errors", "error", "FUSE fails"),
                                         Self.finding("system.fs_cache.low", "warning", "Cache is cold")])[.filesystem]
        #expect(row?.state == .critical)
        #expect(row?.fact == "FUSE fails")
    }

    @Test func aFailingSyncIsTheSyncRowsAndStorageStaysHealthy() {
        let cards = Self.with(Self.card("system.storage", "warning", [Self.metric("s3", "9", 9)]))
        let rows = Self.rows(cards, [Self.finding("system.storage.sync_failing", "warning", "Photos is not syncing")])
        #expect(rows[.sync]?.state == .warning)
        #expect(rows[.sync]?.fact == "Photos is not syncing")
        #expect(rows[.storage]?.state == .healthy)
        #expect(HealthCheck(findingClass: "system.storage.low_disk", cardID: "system.storage") == .storage)
        // Without the finding that explains it, the card's word stands.
        #expect(Self.rows(cards)[.storage]?.state == .warning)
        // A vault whose runs keep stalling (server 1.46.0) is a sync matter too: Sync must not read healthy beside it.
        let stalling = Self.rows(cards, [Self.finding("system.storage.sync_stalling", "warning", "Budgeted keeps stalling")])
        #expect(stalling[.sync]?.state == .warning)
        #expect(stalling[.storage]?.state == .healthy)
    }

    @Test func aSyncInTroubleIsNeverCalledNoneFailing() {
        var overview = FleetSamples.overview(status: "healthy")
        overview.cards = [Self.card("system.storage", "healthy", [Self.metric("s3", "2", 2)])]
        func sync(_ context: HealthCheckRow.Context) -> HealthCheckRow? {
            HealthCheckRow.rows(overview, context).first { $0.check == .sync }
        }
        let row = sync(.init(troubledSyncs: 1, hasFailedFiles: true))
        #expect(row?.fact == "A sync needs a look")
        #expect(row?.figure == "2 vaults with a bucket")
        #expect(sync(.init(troubledSyncs: 2))?.fact == "2 syncs need a look")
        // A file failed in a round that still runs: no one is asked yet, as on Home.
        let running = sync(.init(syncing: "Syncing", hasFailedFiles: true))
        #expect(running?.state == .healthy && running?.fact == "2 vaults with a bucket" && running?.figure == "Syncing")
    }

    @Test func aSyncInTroubleIsTheSameInRowChipAndTitle() {
        let cards = Self.with(Self.card("system.storage", "healthy", [Self.metric("s3", "2", 2)]))
        var overview = FleetSamples.overview(status: "healthy")
        overview.cards = cards
        func read(_ findings: [HealthFindings.Finding], troubled: Int) -> (row: HealthCheckRow?, headline: HealthHeadline) {
            let rows = HealthCheckRow.rows(overview, .init(findings: findings, troubledSyncs: troubled))
            return (rows.first { $0.check == .sync }, HealthHeadline(rows: rows, findings: findings, troubledSyncs: troubled))
        }
        let plain = read([], troubled: 1)
        #expect(plain.row?.state == .warning && plain.row?.fact == "A sync needs a look")
        #expect(plain.headline == HealthHeadline(state: .warning, title: "1 thing needs attention"))
        #expect(read([], troubled: 2).headline.title == "2 things need attention")
        // The server's own new finding says it already; one somebody has seen doesn't.
        let failing = "system.storage.sync_failing"
        let told = read([Self.finding(failing)], troubled: 1)
        #expect(told.headline.title == "1 thing needs attention" && told.row?.state == .warning)
        let seen = read([Self.finding(failing, state: "acknowledged")], troubled: 1)
        #expect(seen.headline.title == "1 thing needs attention" && seen.headline.detail == "1 more already seen")
        #expect(seen.row?.fact == "A sync needs a look")
    }

    @Test func whatCouldNotBeCheckedIsUnknownAndSaysWhy() {
        let rows = Self.rows(Self.with(Self.card("system.db", "unknown", reason: "The database did not answer")))
        #expect(rows[.database]?.state == .unknown)
        #expect(rows[.database]?.fact == "The database did not answer")
        #expect(Self.rows(Self.quiet, [Self.finding("system.db.unavailable")])[.database]?.state == .unknown)
        // A server that sends no card at all is never healthy.
        #expect(Self.rows([]).values.allSatisfy { $0.state == .unknown && $0.fact == "Not measured" })
    }

    @Test func anUnreachableServerKeepsItsReadingsAndLosesItsStates() {
        let rows = Self.rows(reachable: false)
        #expect(rows.values.allSatisfy { $0.state == .unknown })
        #expect(rows[.runtime]?.fact == "37 of 37 services running")
    }

    @Test func theHeadlineAnswersTheQuestion() {
        let calm = Array(Self.rows().values)
        func say(_ findings: [HealthFindings.Finding], _ rows: [HealthCheckRow]? = nil) -> HealthHeadline {
            HealthHeadline(rows: rows ?? calm, findings: findings)
        }
        #expect(say([]) == HealthHeadline(state: .healthy, title: "All is well"))
        #expect(say([Self.finding("a")]) == HealthHeadline(state: .warning, title: "1 thing needs attention"))
        #expect(say([Self.finding("a"), Self.finding("b", "error")]).title == "2 things need attention")
        #expect(say([Self.finding("a"), Self.finding("b", "error")]).state == .critical)
        #expect(say([Self.finding("a"), Self.finding("b", state: "acknowledged")]).detail == "1 more already seen")
        #expect(say([Self.finding("a", state: "silenced")])
            == HealthHeadline(state: .warning, title: "Nothing new", detail: "1 silenced, still open"))
        #expect(say([Self.finding("a", state: "acknowledged"), Self.finding("b", state: "silenced")])
            == HealthHeadline(state: .warning, title: "Nothing new", detail: "1 problem still open, already seen"))
        // Silenced ones are counted under "silenced" only.
        #expect(say([Self.finding("a"), Self.finding("b", state: "silenced")]).detail == nil)
        let one = Array(Self.rows(Self.with(Self.card("system.db", reason: "No"))).values)
        #expect(say([], one) == HealthHeadline(state: .unknown, title: "1 check can’t report", detail: "The others found nothing wrong"))
        // A check the server marks without a finding: the title follows its chip.
        var marked = calm
        marked[0].state = .warning
        marked[0].fact = "Error rate is above 2%."
        #expect(say([], marked) == HealthHeadline(state: .warning, title: "1 check needs a look", detail: "Error rate is above 2%."))
        marked[1].state = .critical
        #expect(say([], marked) == HealthHeadline(state: .critical, title: "2 checks need a look"))
        // With a finding open, the finding is the news.
        #expect(say([Self.finding("a")], marked).title == "1 thing needs attention")
    }

    // MARK: What stands open

    @Test func theWorstStandFirstAndTheRestIsCounted() {
        let stack = FindingStack(Self.findings([
            Self.finding("w1"), Self.finding("w2", state: "acknowledged"), Self.finding("s", "error", state: "silenced"),
            Self.finding("w3"), Self.finding("e1", "error", state: "acknowledged"), Self.finding("e2", "error"),
        ]))
        #expect(stack.attention.map(\.findingClass) == ["e2", "e1", "w1", "w3", "w2"])
        #expect(stack.silencedCount == 1)
        let (shown, folded) = stack.entries(cleared: [])
        #expect(shown.map(\.id) == ["e2", "e1", "w1"])
        #expect(folded == 2)
        #expect(stack.entries(cleared: [], all: true).shown.count == 5)
    }

    @Test func oneThatClearedStaysInItsPlaceAndPushesNoneOut() {
        let before = [Self.finding("a"), Self.finding("b", openedAt: Self.noon), Self.finding("c")]
        var now = Self.findings([Self.finding("a"), Self.finding("c"), Self.finding("d")])
        now.checkedAt = Self.noon.addingTimeInterval(6 * 3_600)
        let cleared = FindingStack.cleared(from: before, now: now)
        #expect(cleared.map(\.id) == ["b"])
        #expect(cleared[0].sentence(now: now.checkedAt).hasSuffix("It was open for 6 h."))
        let entries = FindingStack(now).entries(cleared: cleared).shown
        #expect(entries.map(\.id) == ["a", "b", "c", "d"])
        #expect(entries.map { $0.cleared != nil } == [false, true, false, false])
        // Back again: raised, not resolved. Silenced: not resolved either.
        #expect(FindingStack(Self.findings(before)).entries(cleared: cleared).shown.allSatisfy { $0.cleared == nil })
        #expect(FindingStack.cleared(from: before, now: Self.findings(before.map { var f = $0; f.state = .silenced; return f })).isEmpty)
    }

    @Test func anOlderServersAttentionListIsReadAsFindingsWithoutActions() {
        let overview = FleetSamples.overview(status: "warning", attention: [("system.fuse.errors", "warning", "system.fuse")])
        let findings = HealthFindings(overview)
        #expect(findings.findings.map(\.check) == [.filesystem])
        #expect(findings.findings[0].state == .active && findings.findings[0].remedies.isEmpty && !findings.canManage)
    }

    // MARK: Reasons

    static func read(_ finding: String, catalog: String = "null") throws -> HealthFindingsRead.Response {
        try JSONDecoder().decode(HealthFindingsRead.Response.self, from: Data("""
        {"health":{"overall_status":"warning","error_count":0,"warning_count":1,"unattended_error_count":0,
          "unattended_warning_count":1,"checked_at":1,"silences":[],"can_manage":true,"catalog":\(catalog),"findings":[
          {"class":"system.fuse.errors","subject":"","card_id":"system.fuse","severity":"warning","title":"t","class_title":"c",
           "message":"m","href":null,"metric_key":null,"notifies":true,"state":"active","mark":null\(finding)}]}}
        """.utf8))
    }

    @Test func aServerThatSendsNoReasonsLeavesNothingToSay() throws {
        let read = try Self.read(",\"remedies\":[]")
        #expect(read.why.isEmpty)
        #expect(HealthFindings(read).findings[0].why == FindingWhy())
    }

    @Test func aReasonThisBuildCannotReadCostsOnlyItself() throws {
        let read = try Self.read("""
        ,"remedies":[],"evidence":"no","subjects":[{},{"kind":"vault","id":"4"},7],"opened_at":"soon","opened_count_7d":3
        """)
        let why = HealthFindings(read).findings[0].why
        #expect(why.evidence.isEmpty && why.openedAt == nil)
        #expect(why.subjects.map(\.title) == ["Vault 4"])
        #expect(why.subjects[0].vaultID == 4)
        #expect(FindingWords.often(why.openedOften) == "opened 3 times in 7 days")
    }

    @Test func theReasonsAreReadWithTheRuleInWords() throws {
        let read = try Self.read("""
        ,"evidence":[{"rule":"fuse.error_rate","label":"Failed operations","metric_key":"alertable_error_rate","value":0.031,
          "unit":"ratio","comparison":"gt","threshold":0.02,"window_seconds":3600}],"opened_at":1790856000,
         "remedies":[{"id":"log","label":"Read the log","kind":"shell","href":null,"command":null,"payload":null,"effect":null,"shell":"journalctl -u vaulthalla"}]
        """, catalog: """
        [{"class":"system.fuse.errors","card_id":"system.fuse","title":"c","max_severity":"error","notifies":true,"remedies":[],
          "explanation":{"meaning":"M","causes":["a"],"try":["b"]}}]
        """)
        let why = HealthFindings(read).findings[0].why
        let evidence = try #require(why.evidence.first)
        #expect(FindingWords.value(evidence.value!, unit: evidence.unit, locale: Self.locale) == "3.1%")
        #expect(FindingWords.limit(evidence, locale: Self.locale) == "reported above 2%")
        #expect(FindingWords.window(evidence.windowSeconds) == "in the last hour")
        #expect(why.openedAt == Self.noon)
        #expect(why.explanation == .init(meaning: "M", causes: ["a"], steps: ["b"]))
        #expect(why.shell == [.init(label: "Read the log", line: "journalctl -u vaulthalla")])

        // An action's answer has no reasons: the ones on hand stay.
        let after = HealthFindingsRead.Response(health: read.health, keeping: read)
        #expect(HealthFindings(after).findings[0].why == why)
    }

    @Test func aLimitThatSaysNothingIsNotSaid() {
        func limit(_ unit: String, _ comparison: String?, _ threshold: Double?) -> String? {
            FindingWords.limit(.init(label: "x", value: 1, unit: unit, comparison: comparison, threshold: threshold), locale: Self.locale)
        }
        #expect(limit("boolean", "eq", 0) == nil)
        #expect(limit("count", "gt", 0) == nil)
        #expect(limit("count", nil, 3) == nil)
        #expect(limit("count", "near", 3) == nil)
        #expect(limit("count", "gte", 3) == "reported from 3")
        #expect(limit("seconds", "gt", 300) == "reported above 5 min")
        #expect(FindingWords.window(86_400) == "in the last 24 hours")
        #expect(FindingWords.window(604_800) == "in the last 7 days")
        #expect(FindingWords.window(nil) == nil)
    }

    @Test(arguments: [(0, "0 s"), (42, "42 s"), (90, "1 min"), (3_600, "1 h"), (42_480, "11 h 48 min"), (3_605, "1 h"),
                      (273_600, "3 d 4 h"), (259_260, "3 d")] as [(Int64, String)])
    func durationsHaveTwoPartsAtMost(seconds: Int64, text: String) {
        #expect(FindingWords.duration(seconds) == text)
    }

    @Test func howLongItHasBeenOpen() {
        func open(_ seconds: Double) -> String {
            FindingWords.open(since: Self.noon.addingTimeInterval(-seconds), now: Self.noon, calendar: Self.calendar, locale: Self.locale)
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        #expect(open(30) == "Open since 11:59 AM, less than a minute")
        #expect(open(3 * 3_600) == "Open since 9:00 AM, 3 h")
        #expect(open(26 * 3_600).hasPrefix("Open since Sep 30") && open(26 * 3_600).hasSuffix(", 1 d 2 h"))
    }

    // MARK: Trends

    static func trend(_ key: String, _ unit: String, _ values: [Double], step: Double = 300) -> HealthTrend {
        .init(key: key, label: key, unit: unit, points: values.enumerated().map {
            .init(date: noon.addingTimeInterval(Double($0.offset) * step), value: $0.element)
        })
    }

    @Test func aMetricFindsItsSeriesInTheUnitOfTheRule() {
        let day = DayTrends(until: Self.noon, series: [
            Self.trend("db_connections_total", "count", [8, 10]), Self.trend("db_connection_pressure", "ratio", [0.08, 0.1]),
            Self.trend("operations_failed_24h", "count", [1]),
        ])
        #expect(day.trend(cardID: "system.db", metricKey: "connections")?.key == "db_connection_pressure")
        #expect(day.trend(cardID: "system.db", metricKey: "connections", unit: "count")?.key == "db_connections_total")
        #expect(day.trend(cardID: "system.db", metricKey: "size") == nil)
        #expect(day.trend(cardID: "system.operations", metricKey: "failed_24h") == nil, "one sample is no trend")

        var finding = Self.finding("system.db.connections_high")
        finding.why.evidence = [.init(label: "In use", metricKey: "connections", value: 0.9, unit: "ratio", comparison: "gt", threshold: 0.8)]
        #expect(day.chart(of: finding)?.trend.key == "db_connection_pressure")
        #expect(day.chart(of: finding)?.limit?.threshold == 0.8)
        // A limit in another unit than what was recorded can't be drawn on it.
        finding.why.evidence[0].unit = "seconds"
        #expect(day.chart(of: finding) != nil && day.chart(of: finding)?.limit == nil)
        finding.why.evidence = []
        #expect(day.chart(of: finding) == nil)
    }

    @Test func aSparklineStartsAtZeroAndBreaksWhereSamplesAreMissing() {
        #expect(Self.trend("x", "count", [8, 10]).domain == 0...10)
        #expect(Self.trend("x", "count", [0, 0]).domain == 0...1)
        var gap = Self.trend("x", "count", [1, 2, 3, 4, 5])
        gap.points.remove(at: 2)
        #expect(gap.runs.count == 1, "one late sample is no gap")
        gap = Self.trend("x", "count", [1, 2, 3, 4, 5, 6, 7, 8])
        gap.points.removeSubrange(3...5)
        #expect(gap.runs.map(\.count) == [3, 2])
    }
}
