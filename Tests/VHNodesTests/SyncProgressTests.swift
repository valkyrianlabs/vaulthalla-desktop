import Foundation
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// Live sync progress (the server's design/sync/progress.md): one subscription per connection on a node that has the
/// capability, complete events that need no question back, polling when there is no subscription, and texts that say no
/// more than the server knows.
@Suite struct SyncProgressTests {
    // MARK: Samples

    static func tally(_ files: Int64, _ bytes: Int64) -> WsModel.SyncTally { .init(files: files, bytes: bytes) }

    static func file(_ path: String = "/Reels/reel 4.mov", bytes: Int64 = 1000, done: Int64 = 0, fetched: Int64? = nil,
                     state: String = "active", retry: WsModel.SyncFile.Retry? = nil) -> SyncMovingFile {
        .init(fileID: 1, path: path, bytes: bytes, direction: "up", state: state, bytesDone: done, bytesFetched: fetched,
              bytesPerSecond: nil, startedAt: 100, endedAt: nil, partsRetried: 0, error: nil, retry: retry)
    }

    static func round(run: String = "r1", status: String = "running", total: WsModel.SyncTally = tally(10, 1000),
                      done: WsModel.SyncTally = tally(4, 400), failed: WsModel.SyncTally = tally(0, 0),
                      waiting: WsModel.SyncTally = tally(5, 500), moved: Int64 = 450, removals: Int64 = 0,
                      left: WsModel.SyncTimeLeft? = nil, active: [SyncMovingFile] = []) -> SyncRound {
        .init(run: run, trigger: "schedule", scoped: false, phase: status == "running" ? "transferring" : nil, status: status,
              reason: nil, startedAt: 100, endedAt: status == "running" ? nil : 200, total: total, done: done, failed: failed,
              waiting: waiting, bytesMoved: moved, removals: removals, removalsDone: 0, bytesPerSecond: nil, timeLeft: left,
              active: active, activeHidden: 0, failures: [], next: [])
    }

    static func remote(_ id: Int64 = 1, running: SyncRound? = nil, last: SyncRound? = nil,
                       next: SyncRemote.Next = .init(state: "scheduled", dueAt: 1300, afterSeconds: nil)) -> SyncRemote {
        .init(remoteID: id, name: "main", provider: "AWS", storageTier: "deep_archive", bucket: "archive", state: "active",
              access: "full", running: running, last: last, next: next)
    }

    static func vault(_ id: Int64, _ name: String, _ remotes: [SyncRemote]) -> WsModel.SyncVaultProgress {
        .init(vaultID: id, vaultName: name, wholeVault: true, namesHidden: false, remotes: remotes)
    }

    static func answer(_ vaults: [WsModel.SyncVaultProgress], now: Int64 = 1000) -> ScriptedNode.Reply {
        .ok(["now": .number(Double(now)), "vaults": .array(vaults.map { FleetSamples.json($0) })])
    }

    static func negotiated(capable: Bool) -> NodeProtocol {
        NodeProtocol(state: .negotiated, version: 1, serverRange: 1...1,
                     capabilities: capable ? [WsCapability.syncProgress.rawValue] : [],
                     commands: Set(WsCommand.allCases.map(\.rawValue)))
    }

    @MainActor
    static func feed(_ node: HeldNode, capable: Bool = true, clock: ManualClock = ManualClock()) -> SyncFeed {
        let queries = NodeQueries(transport: node, clock: clock)
        queries.protocolChanged(negotiated(capable: capable))
        return SyncFeed(queries: queries)
    }

    @MainActor
    static func connect(_ feed: SyncFeed) async {
        feed.connectionChanged(online: true)
        await feed.pendingSubscription?.value
    }

    // MARK: Following

    /// Worth: one subscription per connection fills the feed, events replace a vault without asking anything back, and
    /// a vault the account lost disappears.
    @MainActor @Test func followsByPushWithoutAskingAgain() async {
        let node = ScriptedNode()
        node.answer("sync.progress.subscribe") { _ in
            Self.answer([Self.vault(3, "Photos", [Self.remote(running: Self.round())]), Self.vault(4, "Documents", [Self.remote()])])
        }
        let feed = Self.feed(HeldNode(node))
        await Self.connect(feed)
        #expect(feed.isFollowing && feed.hasAnswered)
        #expect(feed.ordered.map(\.vaultName) == ["Documents", "Photos"])
        #expect(feed.running.map(\.vaultID) == [3])
        #expect(feed.badge == "45%")

        feed.changed(.vault(Self.vault(3, "Photos", [Self.remote(running: Self.round(moved: 620))]), serverNow: 1001))
        #expect(feed.badge == "62%")
        feed.changed(.ended(vaultID: 3))
        #expect(feed.running.isEmpty && feed.badge == nil)
        #expect(feed.ordered.map(\.vaultID) == [4])

        await Self.connect(feed)
        #expect(node.count(of: "sync.progress.subscribe") == 2, "a new connection subscribes again")
        #expect(node.count(of: "sync.progress.get") == 0)
    }

    /// Worth: the sign on the menu bar icon shows for files on their way, not for the empty check every few minutes, looks
    /// different when one failed or nothing moves, survives into the wait after a bad round, and goes with the connection.
    @MainActor @Test func theSignTellsMovingFromTrouble() async {
        let node = ScriptedNode()
        node.answer("sync.progress.subscribe") { _ in Self.answer([Self.vault(3, "Photos", [Self.remote()])]) }
        let clock = ManualClock()
        let queries = NodeQueries(transport: HeldNode(node), clock: clock)
        queries.protocolChanged(Self.negotiated(capable: true))
        let feed = SyncFeed(queries: queries, now: { Date(timeIntervalSince1970: 1000) })
        await Self.connect(feed)
        #expect(feed.sign == nil)
        func sign(_ remotes: SyncRemote..., now: Int64 = 1000) -> SyncSign? {
            feed.changed(.vault(Self.vault(3, "Photos", remotes), serverNow: now))
            return feed.sign
        }
        #expect(sign(Self.remote(running: Self.round(total: Self.tally(0, 0), moved: 0))) == nil, "a round that only compares")
        #expect(sign(Self.remote(running: Self.round())) == .moving)
        #expect(sign(Self.remote(running: Self.round(total: Self.tally(0, 0), moved: 0, removals: 3))) == .moving)

        let failed = Self.round(failed: Self.tally(1, 100))
        #expect(sign(Self.remote(running: failed)) == .trouble)
        #expect(feed.troubled == 0, "its round isn't over")
        #expect(sign(Self.remote(running: Self.round()), Self.remote(2, running: failed)) == .trouble, "what needs a look comes first")
        let ended = Self.round(status: "error", failed: Self.tally(1, 100))
        #expect(sign(Self.remote(last: ended), Self.remote(2, running: Self.round())) == .trouble)
        #expect(feed.troubled == 1)
        #expect(sign(Self.remote(running: Self.round(run: "r2"), last: ended)) == .moving, "it is being tried again")

        // On its way since 100 with nothing arriving; the server's clock counts, not this Mac's.
        let silent = Self.round(active: [Self.file()])
        #expect(sign(Self.remote(running: silent), now: 130) == .moving, "it has only just begun")
        #expect(sign(Self.remote(running: silent), now: 170) == .trouble)
        #expect(feed.troubled == 1)

        queries.connectionChanged(online: false)
        #expect(feed.sign == nil && feed.troubled == 0, "what is on hand is old")
    }

    /// Worth: a node without the capability is never asked, and one that refuses the subscription is polled by the page.
    @MainActor @Test func anOlderNodeIsNotAskedAndARefusedSubscriptionIsPolled() async throws {
        let older = ScriptedNode()
        let quiet = Self.feed(HeldNode(older), capable: false)
        await Self.connect(quiet)
        await quiet.refresh()
        #expect(!quiet.isSupported)
        #expect(older.count(of: "sync.progress.subscribe") + older.count(of: "sync.progress.get") == 0)

        let node = ScriptedNode()
        node.answer("sync.progress.subscribe") { _ in .fail(.error("busy")) }
        node.answer("sync.progress.get") { _ in Self.answer([Self.vault(3, "Photos", [Self.remote()])]) }
        let held = HeldNode(node)
        let feed = Self.feed(held)
        await Self.connect(feed)
        #expect(!feed.isFollowing && feed.error != nil)
        let page = Task { await feed.observe() }
        try await waitUntil("the page asked", signals: [held.changes]) { feed.hasAnswered }
        #expect(feed.vaults.count == 1 && feed.error == nil)
        page.cancel()
    }

    /// Worth: when a round ends, the copies on screen are asked for again; while it only moves on, they aren't.
    @MainActor @Test func theCopiesAreAskedAgainWhenARoundEnds() async {
        let node = ScriptedNode()
        node.answer("sync.progress.subscribe") { _ in Self.answer([Self.vault(3, "Photos", [Self.remote(running: Self.round())])]) }
        node.answer("sync.parity.get") { _ in
            .ok(["vault_id": 3, "vault_name": "Photos", "whole_vault": true, "names_hidden": false, "remotes": []])
        }
        let feed = Self.feed(HeldNode(node))
        await Self.connect(feed)
        let copies = feed.queries.query(Ws.Sync.Parity.Get.self, .init(vaultID: 3))
        await copies.refresh()
        #expect(!copies.isStale)
        feed.changed(.vault(Self.vault(3, "Photos", [Self.remote(running: Self.round(moved: 700))]), serverNow: 1001))
        #expect(!copies.isStale)
        feed.changed(.vault(Self.vault(3, "Photos", [Self.remote(last: Self.round(status: "success"))]), serverNow: 1002))
        #expect(copies.isStale)
    }

    /// Worth: only the event's own frame is read, whole, and the last one for a vault says that it ended.
    @Test func theEventIsReadFromItsFrame() throws {
        func frame(_ command: String, _ data: JSONValue?, requestId: String? = nil) -> UnsolicitedMessage {
            UnsolicitedMessage(command: command, status: nil, requestId: requestId, data: data, message: nil, frame: .null)
        }
        let sent = Self.vault(3, "Photos", [Self.remote(running: Self.round(active: [Self.file(done: 10)]))])
        let data: JSONValue = ["now": 1000, "vault": FleetSamples.json(sent)]
        guard case .vault(let read, let now) = SyncProgressChange(frame("sync.progress.changed", data)) else {
            Issue.record("not read")
            return
        }
        #expect(read == sent && now == 1000)
        guard case .ended(3) = SyncProgressChange(frame("sync.progress.changed", ["vault_id": 3, "subscribed": false])) else {
            Issue.record("the end was not read")
            return
        }
        #expect(SyncProgressChange(frame("fs.changed", data)) == nil)
        #expect(SyncProgressChange(frame("sync.progress.changed", data, requestId: "r1")) == nil)
        #expect(SyncProgressChange(frame("sync.progress.changed", ["now": 1000, "vault": ["vault_id": 3]])) == nil)
    }

    // MARK: Words

    /// Worth: 100% is said only when it is true, and a round of deletions or empty files still moves.
    @Test func progressIsNeverRoundedUpToDone() {
        #expect(Self.round(total: Self.tally(10, 1_000_000), moved: 999_999).percentText == "99%")
        #expect(Self.round(total: Self.tally(4, 0), done: Self.tally(1, 0), moved: 0).percentText == "25%")
        #expect(Self.round(total: Self.tally(0, 0), done: Self.tally(0, 0), moved: 0, removals: 8).hasWork)
        #expect(!Self.round(total: Self.tally(0, 0)).hasWork)
        #expect(Self.file(bytes: 1000, done: 0, fetched: 500).fraction == 0.25, "half its way is fetching")
    }

    /// Worth: the time left is a range no finer than it is known, and says why the end is slower.
    @Test func theTimeLeftIsAHonestRange() {
        func left(_ low: Int64, _ high: Int64) -> String? {
            Self.round(left: .init(lowSeconds: low, highSeconds: high, alone: nil)).timeLeftText
        }
        #expect(Self.round().timeLeftText == nil, "nothing is said before the server can tell")
        #expect(left(2400, 3000) == "40 to 50 min left")
        #expect(left(3000, 4200) == "50 min to 1 h 10 min left")
        #expect(left(20, 300) == "up to 5 min left")
        #expect(left(20, 40) == "less than a minute left")
        #expect(left(6600, 6700) == "about 1 h 50 min left")

        let alone = WsModel.SyncTimeLeft.Alone(files: 1, bytes: 400, seconds: 2700, bytesPerSecond: 8_700_000)
        let time = WsModel.SyncTimeLeft(lowSeconds: 2400, highSeconds: 3000, alone: alone)
        #expect(Self.round(left: time).slowEndText
            == "The last large file goes alone, at about 8.7 MB/s, so the end is slower than now.")
        #expect(Self.round(waiting: Self.tally(0, 0), left: time, active: [Self.file()]).slowEndText
            == "One file is left. A single upload runs at about 8.7 MB/s here.")
    }

    /// Worth: countdowns run on the server's clock, which may be off from this Mac's.
    @Test func countdownsFollowTheServersClock() {
        let received = Date(timeIntervalSince1970: 5000)
        let clock = ServerClock(serverNow: 1000, received: received)
        let retry = WsModel.SyncFile.Retry(part: 374, parts: 752, attempt: 2, attempts: 6, nextTryAt: 1007, cause: "connection")
        let file = Self.file(state: "retrying", retry: retry)
        #expect(file.retryText(clock: clock, now: received)
            == "The connection dropped at part 374 of 752. That part goes again in 7 s (retry 2 of 6); the parts before it are kept.")
        #expect(file.retryText(clock: clock, now: received.addingTimeInterval(30))?.contains("goes again now") == true)
        #expect(Self.remote().nextText(clock: clock, now: received) == "Next round in 5 min")
        #expect(Self.remote(next: .init(state: "after_running", dueAt: nil, afterSeconds: 300)).nextText(clock: clock, now: received)
            == "Next round 5 min after this one")
        #expect(clock.date(1000) == received)
    }

    /// Worth: a copy says who vouches for it; the server's own records are never called the provider's word.
    @Test func aCopySaysWhatConfirmsIt() {
        func copy(held: WsModel.SyncTally, listed: Int64, checksum: Int64, records: WsModel.SyncTally) -> SyncCopy {
            SyncCopy(remoteID: 1, name: "main", provider: "AWS", storageTier: "deep_archive", bucket: "archive", state: "active",
                     access: "full", all: Self.tally(10, 1000), held: held,
                     proof: .init(listed: Self.tally(listed, 0), checksum: Self.tally(checksum, 0), records: records),
                     missing: [], listedAt: nil, lastSuccessAt: nil, surveyedAt: 1000)
        }
        let now = Date(timeIntervalSince1970: 1000)
        let partial = copy(held: Self.tally(8, 800), listed: 0, checksum: 6, records: Self.tally(2, 200))
        #expect(!partial.isComplete)
        #expect(partial.filesText == "8 of 10 files")
        #expect(partial.fraction == 0.8 && abs(partial.confirmedFraction - 0.6) < 0.001)
        #expect(partial.evidence(now: now) == ["Upload confirmed by the provider's checksum: 6 files.",
                                               "Known only from the server's records: 2 files."])
        let whole = copy(held: Self.tally(10, 1000), listed: 0, checksum: 0, records: Self.tally(10, 1000))
        #expect(whole.isComplete && whole.fraction == 1 && whole.confirmedFraction == 0)
        #expect(whole.evidence(now: now) == ["Known only from the server's records: all 10."])
        #expect(SyncMissingReason("something_new").label == "something new")
    }
}
