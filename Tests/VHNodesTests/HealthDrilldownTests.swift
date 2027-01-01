import Foundation
import Testing
import VHContract
import VHCore
@testable import VHNodes

/// From a finding to what happened around it and the records it is about (Sources/VHNodes/Health/FindingTimeline,
/// SyncProgress/SyncRuns).
@Suite struct HealthDrilldownTests {
    static let noon = HealthOverviewTests.noon
    static let now = Int64(noon.timeIntervalSince1970)

    // MARK: Around that time

    static func event(_ kind: String, _ ago: Int64, class name: String? = nil, _ title: String? = nil, vault: Int64? = nil, run: Int64? = nil,
                      error: String? = nil, severity: String? = nil, before: String? = nil) -> WsModel.HealthEvent {
        .init(kind: kind, at: now - ago, message: "\(kind) \(ago)", severity: severity, previousSeverity: before, class: name,
              subject: name == nil ? nil : "", title: title, evidence: [], subjects: [], version: "1.46.0", previousVersion: "1.45.0",
              vaultID: vault, vaultName: vault.map { "V\($0)" }, error: error, runID: run)
    }

    static func answer(_ events: [WsModel.HealthEvent], truncated: Bool = false, until: Int64 = now, omitted: [String] = [])
        -> Ws.Health.Events.List.Response {
        .init(events: events, since: 0, until: until, limit: 200, truncated: truncated, omitted: omitted)
    }

    static func finding(openedAgo: Int64) -> HealthFindings.Finding {
        HealthOverviewTests.finding("system.fuse.errors", openedAt: Date(timeIntervalSince1970: TimeInterval(now - openedAgo)))
    }

    @Test func asksFromAnHourBeforeItOpenedAndNeverForMoreThanTheServerAnswers() {
        let opened = Self.noon.addingTimeInterval(-7_200)
        let asked = FindingTimeline.request(opened: opened, now: Self.noon)
        #expect(asked.since == .value(Self.now - 7_200 - 3_600) && asked.until == nil)
        // One key as time goes on: the answer is not asked for again.
        #expect(asked == FindingTimeline.request(opened: opened, now: Self.noon.addingTimeInterval(600)))
        let old = FindingTimeline.request(opened: Self.noon.addingTimeInterval(-200 * 86_400), now: Self.noon)
        let back = Self.now - (old.since?.wrapped ?? 0)
        #expect(back >= 89 * 86_400 && back <= 90 * 86_400)
    }

    @Test func eachKindSaysWhatHappenedAndTheFindingsOwnEventsAreItsOwn() {
        let timeline = FindingTimeline(of: Self.finding(openedAgo: 600), newest: Self.answer([
            Self.event("config_changed", 10), Self.event("sync_failed", 20, vault: 3, run: 77, error: "Slow Down"),
            Self.event("finding_severity_changed", 30, class: "system.db.high", "Too many connections", severity: "error", before: "warning"),
            Self.event("finding_opened", 600, class: "system.fuse.errors", "Filesystem errors", severity: "warning"),
            Self.event("version_changed", 700), Self.event("server_started", 800), Self.event("from_the_future", 900),
        ], omitted: ["config_changed"]))
        #expect(timeline.omitsConfiguration)
        #expect(timeline.moments.map(\.kind) == [.configured, .syncFailed, .changed, .opened, .updated, .started, .other])
        #expect(timeline.moments.map(\.title) == ["config_changed 10", "A sync of V3 failed", "Too many connections", "This finding opened",
                                                  "The server started with version 1.46.0", "The server started", "from_the_future 900"])
        #expect(timeline.moments[1].run == SyncRunReference(vaultID: 3, vaultName: "V3", runID: 77))
        #expect(timeline.moments[1].detail == "Slow Down")
        #expect(timeline.moments[2].detail == "Before: Warning. Now: Critical" && timeline.moments[2].state == .critical)
        #expect(timeline.moments.map(\.isOwn) == [false, false, false, true, false, false, false])
        #expect(Set(timeline.moments.map(\.id)).count == 7)
    }

    @Test func whatCameAfterItClearedIsLeftOut() {
        let clear = Self.event("finding_cleared", 300, class: "system.fuse.errors")
        let timeline = FindingTimeline(of: Self.finding(openedAgo: 600), newest: Self.answer([
            Self.event("server_started", 100), clear, Self.event("finding_opened", 600, class: "system.fuse.errors"),
            // An earlier occurrence ended before this one began.
            Self.event("finding_cleared", 900, class: "system.fuse.errors"),
        ]))
        #expect(timeline.moments.map(\.kind) == [.cleared, .opened, .cleared])
    }

    @Test func failedSyncsOfOneVaultInARowAreOneLineButEachIsAMoment() {
        let timeline = FindingTimeline(of: Self.finding(openedAgo: 600), newest: Self.answer([
            Self.event("sync_failed", 10, vault: 3, run: 9), Self.event("sync_failed", 20, vault: 3, run: 8),
            Self.event("sync_failed", 30, vault: 4, run: 7), Self.event("sync_failed", 40, vault: 3, run: 6),
            // Without its run there is nothing to open, and nothing to lead to.
            Self.event("sync_failed", 50, vault: 3),
        ]))
        #expect(timeline.moments.count == 5)
        #expect(timeline.rows.map(\.title) == ["2 syncs of V3 failed", "A sync of V4 failed", "A sync of V3 failed", "A sync of V3 failed"])
        #expect(timeline.rows[0].moment.run?.runID == 9)
        #expect(timeline.rows[0].since == Self.noon.addingTimeInterval(-20))
        #expect(timeline.rows[3].moment.run == nil)
    }

    @Test func aLongListKeepsTheHourAroundTheOpening() {
        let finding = Self.finding(openedAgo: 90_000)
        let newest = Self.answer([Self.event("server_started", 10), Self.event("server_started", 20)], truncated: true)
        #expect(FindingTimeline(of: finding, newest: newest).rows.map(\.isFollowedByGap) == [false, true])
        let opening = Self.answer([Self.event("finding_opened", 90_000, class: "system.fuse.errors"), Self.event("version_changed", 90_100)],
                                  until: Self.now - 86_400)
        let timeline = FindingTimeline(of: finding, newest: newest, opening: opening)
        #expect(timeline.rows.map(\.moment.kind) == [.started, .started, .opened, .updated])
        #expect(timeline.rows.map(\.isFollowedByGap) == [false, true, false, false])
        // The two answers meet: no gap, and nothing twice.
        let meeting = Self.answer([Self.event("server_started", 20), Self.event("finding_opened", 30, class: "system.fuse.errors")], until: Self.now)
        let whole = FindingTimeline(of: finding, newest: newest, opening: meeting)
        #expect(whole.rows.map(\.isFollowedByGap) == [false, false, false])
    }

    // MARK: Records

    @Test func aFailedOperationIsNamedByItsRowAndItsTable() {
        func subject(_ text: String) throws -> FindingWhy.Subject? {
            FindingWhy(finding: try JSONDecoder().decode(JSONValue.self, from: Data(#"{"subjects": [\#(text)]}"#.utf8))).subjects.first
        }
        #expect(try! subject(#"{"kind": "operation", "id": "share_upload", "name": "upload", "record_id": "9f"}"#)?.operation
            == OperationReference(source: "share_upload", id: "9f"))
        // An older server names only the table.
        #expect(try! subject(#"{"kind": "operation", "id": "operation", "record_id": null}"#)?.operation == nil)
        #expect(try! subject(#"{"kind": "pool", "id": "fuse", "record_id": "3"}"#)?.operation == nil)
    }

    // MARK: Sync runs

    static func run(_ id: Int64 = 1, _ status: String = "success", ended: Bool = true, heartbeat: Int64? = nil, seconds: Int64? = 42,
                    ops: Int64 = 0, failed: Int64 = 0, conflicts: Int64 = 0, up: Int64 = 0, down: Int64 = 0, retry: Int64 = 0,
                    code: String? = nil, message: String? = nil, stall: String? = nil, trigger: String = "schedule") -> WsModel.SyncRun {
        .init(id: id, runUUID: "u\(id)", status: status, trigger: trigger, retryAttempt: retry, startedAt: now - 2_000,
              endedAt: ended ? now - 1_958 : nil, heartbeatAt: heartbeat, durationSeconds: ended ? seconds : nil, numOpsTotal: ops,
              numFailedOps: failed, numConflicts: conflicts, bytesUp: up, bytesDown: down, errorCode: code, errorMessage: message,
              stallReason: stall)
    }

    @Test func aRunWithoutASignOfLifeIsNotRunning() {
        let fresh = Self.run(1, "running", ended: false, heartbeat: Self.now - 100)
        #expect(fresh.state(now: Self.noon) == .running)
        #expect(fresh.lengthText(now: Self.noon) == "for 33 min so far")
        let old = Self.run(1, "running", ended: false, heartbeat: Self.now - 1_500)
        #expect(old.state(now: Self.noon) == .silent)
        #expect(old.lengthText(now: Self.noon, calendar: HealthOverviewTests.calendar, locale: HealthOverviewTests.locale)?
            .replacing("\u{202f}", with: " ") == "no sign of life since 11:35 AM")
        // Without any sign its start is the last one.
        #expect(Self.run(1, "pending", ended: false).state(now: Self.noon) == .silent)
        // It is the server's clock that counts, not this Mac's.
        #expect(old.state(clock: ServerClock(ahead: -1_450), now: Self.noon) == .running)
        // One that ended is what it ended as, and one of a newer server isn't guessed at.
        #expect(Self.run().state(now: Self.noon.addingTimeInterval(1e6)) == .success)
        #expect(Self.run(1, "paused").state(now: Self.noon) == .unknown)
    }

    @Test func aRunSaysHowLongHowMuchAndWhy() {
        let locale = HealthOverviewTests.locale
        #expect(Self.run().lengthText(now: Self.noon) == "42 s")
        #expect(Self.run(seconds: 0).lengthText(now: Self.noon) == "less than a second")
        #expect(Self.run().amountText(locale: locale) == "no operations")
        #expect(Self.run(ops: 1, failed: 1, conflicts: 2, down: 2_000).amountText(locale: locale)
            == "1 operation, 2 kB received, 1 failed, 2 conflicts")
        #expect(Self.run(code: "X", message: "It broke").reason == "It broke")
        #expect(Self.run(code: "X", stall: "Over budget").reason == "Over budget")
        #expect(Self.run(code: "X", message: "").reason == "X")
        #expect(Self.run().triggerText == "by the schedule" && Self.run(retry: 2).triggerText == "as retry 2")
        #expect(Self.run(trigger: "manual").triggerText == "by hand")
        // Before server 1.46.0 that was "Sync now" too, not only a bucket's notification.
        #expect(Self.run(trigger: "webhook").triggerText == "outside the schedule")
        let label = Self.run(1, "error", message: "It broke").label(now: Self.noon, calendar: HealthOverviewTests.calendar, locale: locale)
        #expect(label.hasPrefix("Failed, ") && label.hasSuffix(", 42 s, no operations, It broke"))
    }

    @Test func newRunsAndOlderPagesStayOneList() {
        func page(_ ids: ClosedRange<Int64>, next: Int64?) -> WsModel.VaultSyncRuns {
            .init(vaultID: 3, runs: ids.reversed().map { Self.run($0) }, limit: 3, nextBefore: next)
        }
        var history = SyncRunHistory()
        history.take(newest: page(8...10, next: 8))
        history.take(older: page(5...7, next: 5))
        #expect(history.runs.map(\.id) == [10, 9, 8, 7, 6, 5] && history.nextBefore == 5)
        // Two new ones push two out of the newest page: they stay.
        history.take(newest: page(10...12, next: 10))
        #expect(history.runs.map(\.id) == [12, 11, 10, 9, 8, 7, 6, 5] && history.nextBefore == 5)
        // Nothing in common: whatever is in between is unknown, so it starts anew.
        history.take(newest: page(30...32, next: 30))
        #expect(history.runs.map(\.id) == [32, 31, 30] && history.nextBefore == 30)
        // All there is, as after the server tidied up.
        history.take(newest: page(32...32, next: nil))
        #expect(history.runs.map(\.id) == [32] && history.nextBefore == nil)
    }

    @Test func oneRunIsAskedForByItsId() {
        let asked = SyncRunHistory.request(SyncRunReference(vaultID: 3, vaultName: "V3", runID: 77))
        #expect(asked.vaultID == 3 && asked.beforeID == .value(78) && asked.limit == .value(1))
    }

    // MARK: Trends

    @Test func theRangeIsReadWhereItIsKeptAndFitsTheChart() {
        func point(_ at: Int64, _ value: Double, _ low: Nullable<Double>?, _ high: Nullable<Double>?) -> WsModel.StatsTrends.Serie.Point {
            .init(createdAt: at, value: value, min: low, avg: nil, max: high)
        }
        let trend = HealthTrend(.init(key: "x", label: "X", unit: "count", snapshotType: "system", points: [
            point(300, 5, .value(1), .value(9)), point(600, 5, .value(2), .value(20)), point(900, 5, .null, .null),
            point(1_200, 5, nil, nil), point(1_500, 5, .value(4), .value(6)),
        ]))
        #expect(trend.points.map(\.range) == [1...9, 2...20, nil, nil, 4...6])
        #expect(trend.domain == 0...20)
        #expect(trend.bands.map(\.count) == [2], "no band is drawn to a point without one")
    }

    @Test func failuresAreCountedByTheHour() {
        let until = Self.noon
        func point(_ minutesAgo: Double, _ value: Double) -> HealthTrend.Point {
            .init(date: until.addingTimeInterval(-minutesAgo * 60), value: value)
        }
        let failed = HealthTrend(key: "operations_failed", label: "Failed", unit: "count",
                                 points: [point(0, 1), point(30, 2), point(60, 4), point(600, 0)])
        let day = DayTrends(until: until, series: [failed, HealthOverviewTests.trend("operations_failed_24h", "count", [3, 7])])
        let bars = failed.bars(in: day.window)
        // The point an hour ago stands for what came before it.
        #expect(bars.map(\.value) == [0, 4, 3])
        #expect(bars.last?.to == until && bars.last?.from == until.addingTimeInterval(-3_600))
        #expect(HealthOverviewTests.trend("x", "count", [1, 2]).bars(in: day.window).isEmpty)
        let week = until.addingTimeInterval(-7 * 86_400)...until
        #expect(failed.bars(in: week).allSatisfy { $0.to.timeIntervalSince($0.from) == 6 * 3_600 })

        var finding = HealthOverviewTests.finding("system.operations.failed_recent")
        finding.why.evidence = [.init(label: "Failed", metricKey: "failed_24h", value: 7, comparison: "gte", threshold: 5)]
        #expect(day.chart(of: finding)?.trend.key == "operations_failed")
        #expect(day.chart(of: finding)?.limit == nil, "a day's limit says nothing about an hour")
    }
}
