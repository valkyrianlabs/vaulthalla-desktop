import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// Which files stay on the server's disk: the report is the server's, an unknown price stays unknown, nothing starts
/// but what the person confirmed, and a file that is only in the buckets is never fetched by surprise.
@Suite(.timeLimit(.minutes(1))) struct ServerSpaceTests {
    // MARK: Samples

    private static func count(_ files: Int64, _ bytes: Int64 = 0) -> WsModel.FsFileCount { .init(files: files, bytes: bytes) }

    private static func view(_ path: String = "/tapes", kept: Bool = false, from: String? = nil,
                             below: [WsModel.FsKeepView.BelowItem] = []) -> WsModel.FsKeepView {
        .init(path: path, folder: true, kept: kept, from: from, below: below, files: count(3), onDisk: count(1), remotes: [],
              everythingStays: nil)
    }

    private static func keep(_ path: String = "/tapes", set: Bool = false, toFetch: WsModel.FsFileCount = count(0),
                             sources: [WsModel.FsKeepSet.Source] = [], currency: String? = "USD", free: Int64 = 1 << 40,
                             archived: Int64 = 0, unavailable: Int64 = 0, fetched: WsModel.FsFileCount = count(0),
                             failures: [String] = [], stopped: String? = nil, left: Int64 = 0) -> WsModel.FsKeepSet {
        .init(view: view(path), set: set, toFetch: toFetch, sources: sources, currency: currency, unpriced: nil,
              freeSpace: free, archived: count(archived), archivedFiles: [], unavailable: count(unavailable), fetched: fetched,
              failed: Int64(failures.count), failures: failures.map { .init(path: $0, error: "no") }, stopped: stopped,
              left: count(left))
    }

    private static func stay(_ reason: String, remote: String? = nil, files: Int64 = 1, bytes: Int64 = 10,
                             text: String = "the server's words") -> WsModel.FsFree.Stay {
        .init(reason: reason, text: text, remote: remote, files: files, bytes: bytes, paths: ["/tapes/\(reason)"])
    }

    private static func free(onDisk: Int64 = 3, goes: WsModel.FsFileCount = count(0), stays: [WsModel.FsFree.Stay] = [],
                             readBack: WsModel.FsFileCount = count(0), cost: String? = nil,
                             archivedOnly: WsModel.FsFileCount = count(0), conditions: [String] = [],
                             freed: WsModel.FsFileCount = count(0), stopped: String? = nil, left: Int64 = 0) -> WsModel.FsFree {
        .init(files: count(3), onDisk: count(onDisk), goes: goes, stays: stays, readBack: readBack, readBackCost: cost,
              currency: "USD", archivedOnly: archivedOnly, archivedConditions: conditions, freed: freed, stopped: stopped,
              left: left)
    }

    private static func job(_ id: Int64 = 4, kind: String = "keep", path: String = "/tapes", finished: Bool = false,
                            done: Int64 = 0, error: String? = nil, keep: WsModel.FsKeepSet? = nil,
                            free: WsModel.FsFree? = nil) -> WsModel.FsLocalJob {
        .init(id: id, kind: kind, path: path, folder: true, startedBy: "ada", startedAt: "2026-12-20T10:00:00Z",
              finishedAt: finished ? "2026-12-20T10:05:00Z" : nil, done: count(done, done * 100), total: count(4, 400),
              stopping: false, error: error, keep: keep, free: free)
    }

    private static func item(_ name: String, dir: Bool = false, size: Int64 = 0, onDisk: Bool? = nil,
                             kept: Bool? = nil, setting: String? = nil, leaving: Bool? = nil) -> FileItem {
        var entry = FileBrowsingTests.entry(name, dir: dir, size: size)
        entry.onDisk = onDisk
        entry.kept = kept
        entry.localSetting = setting
        entry.leaving = leaving
        return FileBrowsingTests.items([entry])[0]
    }

    private static func json<T: Encodable>(_ value: T) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))) ?? .null
    }

    private static func node(having commands: Set<String>) -> NodeProtocol {
        .init(state: .negotiated, version: 1, serverName: "vaulthalla", serverVersion: "1.40.0", serverRange: 1...1,
              capabilities: [], commands: commands,
              contract: .init(contractVersion: 3, contractHash: "", wsHash: "", modelsHash: ""))
    }

    // MARK: What is offered

    /// Worth: a server without the background jobs, or one that says nothing, shows nothing of this.
    @MainActor @Test func onlyAServerWithTheJobsManagesItsSpace() {
        func manages(_ commands: Set<String>) -> Bool {
            let queries = NodeQueries(transport: ScriptedNode())
            queries.protocolChanged(Self.node(having: commands))
            return queries.managesServerSpace
        }
        #expect(!manages(["fs.dir.list", "fs.free", "fs.keep.set"]))
        #expect(manages(["fs.local.job.get"]))
        #expect(!NodeQueries(transport: ScriptedNode()).managesServerSpace)
    }

    /// Worth: nothing is offered where the server doesn't say what holds for an item (a local vault, an older server), an
    /// older server isn't offered what it doesn't know, and a vault that keeps its files doesn't offer to free them.
    @Test func onlyWhatTheServerKnowsIsOffered() {
        func menu(_ items: FileItem...) -> ServerSpaceMenu { ServerSpaceMenu(for: items) }
        #expect(menu().isEmpty)
        #expect(menu(Self.item("a.mov", size: 5, onDisk: true)).isEmpty)
        #expect(menu(Self.item("a.mov", onDisk: true, kept: false), Self.item("b.mov")).isEmpty)
        #expect(menu(Self.item("a.mov", onDisk: true, setting: "sideways")).isEmpty)
        // 1.43.0: `kept` alone.
        let old = menu(Self.item("a.mov", onDisk: true, kept: true))
        #expect(old.settings == [.vaultSetting, .keep] && old.current == .keep && !old.offersFree)
        #expect(menu(Self.item("a.mov", onDisk: true, kept: false)).offersFree)
        #expect(!menu(Self.item("a.mov", onDisk: false, kept: false)).offersFree)

        let new = menu(Self.item("a.mov", onDisk: true, kept: false, setting: "vault"))
        #expect(new.settings == [.vaultSetting, .keep, .onlyInBucket] && new.current == .vaultSetting && new.offersFree)
        // A vault that keeps its files.
        #expect(!menu(Self.item("a.mov", onDisk: true, setting: "vault")).offersFree)
        #expect(menu(Self.item("tapes", dir: true, setting: "bucket", leaving: true)).offersFree)
        #expect(!menu(Self.item("tapes", dir: true, setting: "bucket", leaving: false)).offersFree)
        let mixed = menu(Self.item("a", onDisk: true, setting: "vault"), Self.item("b", onDisk: true, setting: "keep"))
        #expect(mixed.current == nil && mixed.settings.count == 3)
    }

    /// Worth: that a file isn't there is said before that it should be, and an unknown shows no mark.
    @Test func marksSayWhatOpeningTakes() {
        #expect(Self.item("a", onDisk: nil, kept: nil).serverMark == nil)
        #expect(Self.item("a", onDisk: true, kept: false).serverMark == nil)
        #expect(Self.item("a", onDisk: false, kept: true).serverMark == .inBucketsOnly)
        #expect(Self.item("a", onDisk: true, kept: true).serverMark == .kept)
        #expect(Self.item("a", dir: true, kept: true).serverMark == .kept)
        // Set to go: still there and gone are two marks, in shape and in words.
        let leaving = Self.item("a", onDisk: true, setting: "bucket", leaving: true)
        #expect(leaving.serverMark == .leaving && leaving.isLeavingServer)
        #expect(Self.item("a", onDisk: false, setting: "bucket", leaving: false).serverMark == .inBucketsOnly)
        #expect(Self.item("t", dir: true, setting: "bucket", leaving: true).serverMark == .leaving)
        #expect(Self.item("t", dir: true, setting: "bucket", leaving: false).serverMark == .onlyInBucket)
        #expect(ServerMark.leaving.symbol != ServerMark.onlyInBucket.symbol && ServerMark.leaving.label != ServerMark.onlyInBucket.label)
        #expect(Self.item("a", onDisk: false).accessibilityName == "a, In the buckets only, not on the server")
        #expect(BucketFetch.bytes(of: Self.item("a", size: 7, onDisk: true)) == nil)
        #expect(BucketFetch.bytes(of: Self.item("a", size: 7, onDisk: false)) == 7)
        #expect(!BucketFetch.asks(100 << 20) && BucketFetch.asks((100 << 20) + 1))
    }

    /// Worth: scrolling past a file that is only in a bucket must not make the server download it. The gallery asked for
    /// its 2048 px picture whenever the 512 px one was ready, and for any picture when the server couldn't say.
    @Test func lookingAtAFolderNeverFetchesAFile() {
        typealias Answer = VaultLanes.ThumbnailAnswer
        func step(_ answer: Answer?, _ inBucketsOnly: Bool) -> ThumbnailStep {
            ThumbnailStep(answer, asked: 2048, inBucketsOnly: inBucketsOnly)
        }
        #expect(step(Answer(.ready, size: 512), false) == .fetch(size: 2048) && step(nil, false) == .fetch(size: 2048))
        #expect(step(Answer(.ready, size: 512), true) == .fetch(size: 512))
        for unsure in [nil, Answer(.error, size: 512), Answer(.ready)] { #expect(step(unsure, true) == .none(isFinal: false)) }
        for inBucketsOnly in [true, false] {
            #expect(step(Answer(.queued, size: 512), inBucketsOnly) == .askAgain)
            #expect(step(Answer(.missing, size: 512), inBucketsOnly) == .none(isFinal: true))
        }
    }

    // MARK: Words

    private static func contract() throws -> [String: Any] {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "contract/wsContract.json")
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    /// Worth: a refusal or a reason the contract knows never reaches a person as a bare code.
    @Test func everyCodeAndReasonTheContractKnowsHasWords() throws {
        let commands = try #require(try Self.contract()["ws"] as? [[String: Any]])
        for name in ["fs.keep.set", "fs.bucket_only.set", "fs.keep.clear", "fs.keep.show", "fs.free", "fs.local.status", "fs.local.job.get",
                     "fs.local.job.stop"] {
            let command = try #require(commands.first { $0["command"] as? String == name })
            let refusals = try #require(command["refusal_kinds"] as? [String])
            let confirmations = (command["confirmations"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
            for code in refusals + confirmations where !ServerSpaceRefusal.generalCodes.contains(code) {
                let words = ServerSpaceRefusal.words(code)
                #expect(words != nil, "\(name) can refuse with \(code), which has no words")
                #expect(words?.contains(code) == false)
            }
        }
        let reasons = Set(WsModel.FsFree.Stay.Reason.allValues + WsModel.FsLocalStatus.Cannot.Reason.allValues
                          + WsModel.FsLocalStatus.Checked.Stay.Reason.allValues)
        #expect(reasons.count > 20)
        for reason in reasons {
            #expect(ServerSpaceReason.words(reason, "A bucket") != nil, "\(reason) has no words")
            #expect(!ServerSpaceReason.nothingCanGo(reason).contains("_"))
        }
        #expect(ServerSpaceReason.lasting.isSubset(of: reasons))
    }

    /// Worth: a reason or code this version doesn't know keeps the server's words instead of a guess, and the bucket it
    /// is about is named.
    @Test func whatIsUnknownKeepsTheServersWords() {
        #expect(ServerSpaceReason.text("moon_phase", bucket: nil, server: "the moon is full") == "The moon is full")
        #expect(ServerSpaceReason.text("moon_phase", bucket: nil) == "It has to stay for now")
        #expect(ServerSpaceReason.text("not_uploaded", bucket: "b2") == "Bucket “b2” doesn't have the current content yet")
        #expect(ServerSpaceReason.text("unproven", bucket: "b2") == "The copy in bucket “b2” couldn't be checked")
        #expect(ServerSpaceReason.nothingCanGo("busy") == "Nothing can be freed now: the vault is busy with something else.")
        #expect(ServerSpaceRefusal.text(.denied("Only an editor may.")) == "Only an editor may.")
        #expect(ServerSpaceRefusal.text(.refused(code: "new", message: "New.")) == "New.")
        #expect(ServerSpaceRefusal.text(.refused(code: "bucket_only_unavailable", message: "It has no bucket.")) == "It has no bucket.")
        #expect(ServerSpaceRefusal.text(.refused(code: "not_releasable", message: "/a stays: it is open")).hasSuffix("it is open"))
    }

    // MARK: Reports

    /// Worth: the price of several items is only a sum when every part is known, and "it fits" holds against the
    /// smallest room any report gave.
    @Test func keepingAddsUpWithoutInventingAPrice() throws {
        #expect(ServerKeepPlan([]) == nil)
        let plan = try #require(ServerKeepPlan([
            Self.keep(toFetch: Self.count(2, 600), sources: [.init(name: "aws", files: 1, bytes: 100, cost: "0.01"),
                                                             .init(name: "b2", files: 1, bytes: 500, cost: "0")], free: 1000),
            Self.keep(toFetch: Self.count(1, 300), sources: [.init(name: "aws", files: 1, bytes: 300, cost: nil)], free: 899),
        ]))
        #expect(plan.toFetch == .init(files: 3, bytes: 900) && plan.freeSpace == 899 && !plan.fits)
        #expect(plan.sources.map(\.bucket) == ["b2", "aws"] && plan.sources.map(\.cost) == [0, nil])
        #expect(plan.spaceText?.hasPrefix("It doesn't fit") == true && plan.actionTitle.hasPrefix("Download "))

        let there = try #require(ServerKeepPlan([Self.keep(free: 0)]))
        #expect(there.fits && there.spaceText == nil && there.actionTitle == "Keep on Server")
        #expect(there.headline.hasPrefix("Everything is on the server already"))
        // Nothing to download isn't the same as everything being there.
        let archived = try #require(ServerKeepPlan([Self.keep(archived: 2, unavailable: 1)]))
        #expect(archived.headline == "There is nothing the server can download now.")
        #expect(archived.notes.count == 2 && archived.notes[0].contains("vh fs restore"))
        // Dollars and euros aren't one price.
        let mixed = try #require(ServerKeepPlan([
            Self.keep(sources: [.init(name: "aws", files: 1, bytes: 1, cost: "1")]),
            Self.keep(sources: [.init(name: "ovh", files: 1, bytes: 1, cost: "1")], currency: "EUR"),
        ]))
        #expect(mixed.currency == nil && mixed.sources.allSatisfy { $0.cost == nil })
    }

    /// Worth: files whose other copies are all archived go only after the switch and the vault's exact name, and the
    /// switch is offered only where it matters.
    @Test func freeingSaysWhatGoesWhatStaysAndWhy() throws {
        let plan = try #require(ServerFreePlan([
            Self.free(goes: Self.count(2, 500), stays: [Self.stay("kept", bytes: 5), Self.stay("not_uploaded", remote: "b2")],
                      readBack: Self.count(1, 50), cost: "0.02"),
            Self.free(stays: [Self.stay("not_uploaded", remote: "b2", files: 2, bytes: 30), Self.stay("not_uploaded", remote: "aws")]),
        ], archivedOk: false))
        #expect(plan.stays.map(\.id) == ["not_uploaded|b2", "not_uploaded|aws", "kept|"])
        #expect(plan.stays[0].count == .init(files: 3, bytes: 40) && plan.stays[0].paths.count == 2)
        #expect(plan.readBackCost == Decimal(string: "0.02") && plan.canFree && !plan.offersArchived)
        #expect(plan.isConfirmed(typed: "", vaultName: "Photos"))
        // A second report that has to download something without a price.
        #expect(ServerFreePlan([Self.free(readBack: Self.count(1), cost: "1"), Self.free(readBack: Self.count(1))],
                               archivedOk: false)?.readBackCost == nil)

        #expect(ServerFreePlan([Self.free(stays: [Self.stay("archived")])], archivedOk: false)?.offersArchived == true)
        let accepted = try #require(ServerFreePlan([Self.free(goes: Self.count(1, 9), archivedOnly: Self.count(1, 9),
                                                              conditions: ["Takes 12 hours", "Takes 12 hours"])], archivedOk: true))
        #expect(accepted.offersArchived && accepted.archivedConditions == ["Takes 12 hours"])
        #expect(!accepted.isConfirmed(typed: "photos", vaultName: "Photos"))
        #expect(accepted.isConfirmed(typed: "Photos", vaultName: "Photos"))
        #expect(ServerFreePlan([Self.free(onDisk: 0)], archivedOk: false)?.headline == "None of it is on the server's disk.")
    }

    /// Worth: an early end, failures and items never started are all said; "Done" only when everything is there.
    @Test func resultsSayWhatIsLeft() {
        func result(_ report: WsModel.FsKeepSet, of total: Int = 1) -> ServerSpaceResult {
            .init([.init(path: "/tapes", keep: report)], action: .keep, of: total)
        }
        #expect(result(Self.keep(set: true)).lines == ["Done. Everything is on the server and stays there."])
        #expect(result(Self.keep(set: true, archived: 1)).lines == ["The setting is made."])
        let early = result(Self.keep(set: true, fetched: Self.count(2, 20), failures: ["/tapes/a"], stopped: "ada stopped it", left: 3),
                           of: 3)
        #expect(early.lines.count == 5 && !early.lines[0].contains("Done") && early.lines[1] == "It ended early: ada stopped it.")
        #expect(early.lines.last == "2 items were not started." && early.problems == ["/tapes/a: no"])

        let freed = ServerSpaceResult([.init(path: "/a", free: Self.free(stays: [Self.stay("open")], stopped: "full.", left: 1)),
                                       .init(path: "/b", error: "Denied.")], action: .free, of: 2)
        #expect(freed.lines == ["Nothing was freed.", "It ended early: full. 1 file was not looked at."])
        #expect(freed.stays.count == 1 && freed.problems == ["/b: Denied."])
    }

    /// Worth: the report is asked for item by item and never with `apply`, so looking changes nothing; a refusal ends it.
    @MainActor @Test func theReportNeverStartsAnything() async throws {
        let node = ScriptedNode()
        let queries = NodeQueries(transport: node, clock: ManualClock())
        node.answer("fs.free") { _ in .ok(Self.json(Ws.Fs.Free.Response(report: Self.free(goes: Self.count(1, 5)), job: nil))) }
        node.answer("fs.keep.set") { payload in
            payload["path"] == "/no" ? .refuse("Not here.", code: "denied")
                : .ok(Self.json(Ws.Fs.Keep.Set.Response(report: Self.keep(toFetch: Self.count(1, 5), free: 4), job: nil)))
        }
        guard case .free(let free) = try await ServerSpacePlan.load(.free, vaultID: 7, paths: ["/a", "/b"], on: queries)
        else { return #expect(Bool(false)) }
        #expect(free.goes == .init(files: 2, bytes: 10) && !free.archivedOk)
        #expect(node.payloads(of: "fs.free") == [["vault_id": 7, "path": "/a"], ["vault_id": 7, "path": "/b"]])

        let keep = try await ServerSpacePlan.load(.keep, vaultID: 7, paths: ["/a"], on: queries)
        #expect(keep.takesAJob && !keep.canStart)
        #expect(node.payloads(of: "fs.keep.set") == [["vault_id": 7, "path": "/a"]])
        await #expect(throws: WsError.self) {
            try await ServerSpacePlan.load(.keep, vaultID: 7, paths: ["/no", "/a"], on: queries)
        }
        #expect(node.count(of: "fs.keep.set") == 2)
    }

    /// Worth: a download is asked about for what the buckets have to send, in folders too, and a folder the server says
    /// nothing about doesn't stand in the way.
    @MainActor @Test func aDownloadCountsWhatTheServerHasToGet() async {
        let node = ScriptedNode()
        let queries = NodeQueries(transport: node, clock: ManualClock())
        queries.protocolChanged(Self.node(having: ["fs.local.job.get", "fs.keep.show"]))
        node.answer("fs.keep.show") { payload in
            payload["path"] == "/f/closed" ? .refuse("No.", code: "denied") : .ok(Self.json(Ws.Fs.Keep.Show.Response(view: .init(
                path: "/tapes", folder: true, kept: false, from: nil, below: [], files: Self.count(5, 500), onDisk: Self.count(2, 100),
                remotes: [], everythingStays: nil))))
        }
        let items = [Self.item("away", size: 30, onDisk: false, kept: false), Self.item("here", size: 40, onDisk: true, kept: false),
                     Self.item("tapes", dir: true, kept: false), Self.item("closed", dir: true, kept: false),
                     Self.item("local", dir: true)]
        #expect(await BucketFetch.needed(for: items, vaultID: 7, on: queries) == .init(files: 4, bytes: 430))
        #expect(node.count(of: "fs.keep.show") == 2)
    }

    // MARK: The run

    @MainActor private static func start(_ node: ScriptedNode, clock: ManualClock) -> ServerSpaceRun {
        ServerSpaceRun(queries: NodeQueries(transport: node, clock: clock))
    }

    /// Worth: items run one after the other, each only once the one before ended; a dropped connection doesn't end the
    /// run; the server's final report is the result.
    @MainActor @Test func itemsRunOneAfterTheOther() async throws {
        let node = ScriptedNode()
        let clock = ManualClock()
        let run = Self.start(node, clock: clock)
        let begun = Mutex<Int64>(0)
        node.answer("fs.keep.set") { _ in
            let id = begun.withLock { $0 += 1; return $0 }
            return .ok(Self.json(Ws.Fs.Keep.Set.Response(report: Self.keep(), job: Self.job(id))))
        }
        let polls = Mutex(0)
        node.answer("fs.local.job.get") { _ in
            let poll = polls.withLock { $0 += 1; return $0 }
            if poll == 1 { return .fail(.disconnected) }
            let id = begun.withLock { $0 }
            let ended = poll != 2
            return .ok(Self.json(Ws.Fs.Local.Job.Get.Response(job: Self.job(
                id, finished: ended, done: 2, keep: ended ? Self.keep(set: true, fetched: Self.count(id)) : nil))))
        }
        let task = Task { await run.start(.keep, vaultID: 7, paths: ["/a", "/b"]) }
        for _ in 0..<4 {
            try await clock.waitForSleepers()
            #expect(run.isRunning && run.outcomes == nil)
            clock.advanceToNextDeadline()
        }
        await task.value
        #expect(run.outcomes?.map(\.path) == ["/a", "/b"] && run.outcomes?.compactMap(\.keep?.fetched.files) == [1, 2])
        #expect(!run.isRunning && run.job == nil)
        #expect(node.payloads(of: "fs.keep.set") == [["vault_id": 7, "path": "/a", "apply": true],
                                                     ["vault_id": 7, "path": "/b", "apply": true]])
    }

    /// Worth: closing the sheet leaves the running item to the server and starts no other.
    @MainActor @Test func closingStartsNoFurtherItem() async throws {
        let node = ScriptedNode()
        let clock = ManualClock()
        let run = Self.start(node, clock: clock)
        node.answer("fs.free") { _ in .ok(Self.json(Ws.Fs.Free.Response(report: Self.free(), job: Self.job(kind: "free")))) }
        node.answer("fs.local.job.get") { _ in
            .ok(Self.json(Ws.Fs.Local.Job.Get.Response(job: Self.job(kind: "free", finished: true, free: Self.free()))))
        }
        let task = Task { await run.start(.free(archivedConfirmed: "Photos"), vaultID: 7, paths: ["/a", "/b"]) }
        try await clock.waitForSleepers()
        run.close()
        clock.advanceToNextDeadline()
        await task.value
        #expect(run.outcomes?.count == 1 && node.count(of: "fs.local.job.stop") == 0)
        #expect(node.payloads(of: "fs.free") == [["vault_id": 7, "path": "/a", "apply": true, "archived_ok": true,
                                                  "confirm": "Photos"]])
    }

    /// Worth: Stop names the job it is about and ends the run with it; a stop the server refused can be tried again.
    @MainActor @Test func stopEndsTheRunningJobOnly() async throws {
        let node = ScriptedNode()
        let clock = ManualClock()
        let run = Self.start(node, clock: clock)
        node.answer("fs.free") { _ in .ok(Self.json(Ws.Fs.Free.Response(report: Self.free(), job: Self.job(9, kind: "free")))) }
        node.answer("fs.local.job.get") { _ in
            .ok(Self.json(Ws.Fs.Local.Job.Get.Response(job: Self.job(9, kind: "free", finished: true,
                                                                     free: Self.free(stopped: "ada stopped it")))))
        }
        node.answer("fs.local.job.stop") { _ in .refuse("Not yours.", code: "denied") }
        let task = Task { await run.start(.free(), vaultID: 7, paths: ["/a", "/b"]) }
        try await clock.waitForSleepers()
        await run.stop()
        #expect(run.stopError == "Not yours." && !run.isStopping)
        node.answer("fs.local.job.stop") { _ in
            .ok(Self.json(Ws.Fs.Local.Job.Stop.Response(job: Self.job(9, kind: "free"))))
        }
        await run.stop()
        #expect(run.stopError == nil && run.isStopping)
        clock.advanceToNextDeadline()
        await task.value
        #expect(node.payloads(of: "fs.local.job.stop").last == ["vault_id": 7, "id": 9])
        #expect(run.outcomes?.map(\.path) == ["/a"])
    }

    /// Worth: a job that vanished (the server restarted) or another one in its place is never taken for this one's end,
    /// and a refused start says why without asking for a job.
    @MainActor @Test func anotherJobIsNotThisOnesEnd() async throws {
        let node = ScriptedNode()
        let clock = ManualClock()
        let run = Self.start(node, clock: clock)
        node.answer("fs.keep.set") { payload in
            payload["path"] == "/b" ? .refuse("busy", code: "local_job_running")
                : .ok(Self.json(Ws.Fs.Keep.Set.Response(report: Self.keep(), job: Self.job(4))))
        }
        node.answer("fs.local.job.get") { _ in
            .ok(Self.json(Ws.Fs.Local.Job.Get.Response(job: Self.job(5, finished: true, keep: Self.keep(set: true)))))
        }
        let task = Task { await run.start(.keep, vaultID: 7, paths: ["/a", "/b"]) }
        try await clock.waitForSleepers()
        clock.advanceToNextDeadline()
        await task.value
        #expect(run.outcomes?.first == .init(path: "/a", error: ServerSpaceRun.gone))
        #expect(run.outcomes?.last?.error == ServerSpaceRefusal.words("local_job_running"))
        #expect(node.count(of: "fs.local.job.get") == 1)
    }

    /// Worth: only a setting of the item's own is taken away; under a folder with another one it gets one that lets it
    /// follow the vault. An older server, which only says `kept`, is asked the same way.
    @MainActor @Test func theVaultsSettingTouchesOnlyTheItemsOwn() async {
        let node = ScriptedNode()
        node.answer("fs.keep.clear") { payload in
            .ok(Self.json(Ws.Fs.Keep.Clear.Response(view: Self.view(kept: payload["path"] == "/both"))))
        }
        node.answer("fs.keep.set") { _ in .ok(Self.json(Ws.Fs.Keep.Set.Response(report: Self.keep(), job: nil))) }
        var below = Self.view("/set/a", from: "/set")
        (below.setting, below.own, below.above, below.aboveFrom) = ("bucket", false, "bucket", .value("/set"))
        let plan = ServerVaultSettingPlan([Self.view("/own", kept: true, from: "/own"), Self.view("/both", kept: true, from: "/both"),
                                           Self.view("/tapes/a", kept: true, from: "/tapes",
                                                     below: [.init(path: "/tapes/a/b", keep: true)]), below])
        #expect(plan.notes.dropFirst() == ["The rest of “/tapes” stays set to “Keep on Server”.",
                                           "The rest of “/set” stays set to “Only in the Bucket”.",
                                           "Items inside with a setting of their own keep it."])
        let queries = NodeQueries(transport: node, clock: ManualClock())
        // Kept below a folder that is only in the bucket: without its own setting its files could leave the server.
        var kept = Self.view("/set/kept", kept: true, from: "/set/kept")
        (kept.setting, kept.own, kept.above, kept.aboveFrom) = ("keep", true, "bucket", .value("/set"))
        #expect(await ServerSpaceRun.vaultSetting(ServerVaultSettingPlan([kept]), vaultID: 7, on: queries) == nil)
        #expect(node.count(of: "fs.keep.clear") == 0 && node.payloads(of: "fs.keep.set").count == 1)
        #expect(await ServerSpaceRun.vaultSetting(plan, vaultID: 7, on: queries) == nil)
        #expect(node.payloads(of: "fs.keep.clear").map { $0["path"] } == ["/own", "/both"])
        #expect(node.payloads(of: "fs.keep.set") == ["/set/kept", "/both", "/tapes/a", "/set/a"].map {
            ["vault_id": 7, "path": .string($0), "keep": false, "apply": true]
        })
    }

    /// Worth: in a vault that keeps its files, nobody is left to think that the ones already gone come back by themselves.
    @Test func goingBackSaysWhatStaysInTheBucket() {
        var view = Self.view()
        #expect(ServerVaultSettingPlan([view]).notes.count == 1)
        view.vaultKeeps = "unless_set"
        let notes = ServerVaultSettingPlan([view]).notes
        #expect(notes.count == 2 && notes[1].contains("2 files") && notes[1].contains("a sync doesn't download them again"))
    }

    // MARK: Only in the bucket

    private static func bucketOnly(_ path: String = "/tapes", setting: String = "vault", own: Bool = false, agreed: Bool = false,
                                   archived: Bool = false, onDisk: Int64 = 3, goes: Int64 = 3,
                                   stays: [WsModel.FsBucketOnlySet.Stay] = []) -> WsModel.FsBucketOnlySet {
        var view = view(path)
        view.setting = setting
        view.own = own
        if agreed { view.archivedOk = .value(.init(at: "2026-12-20T10:00:00Z", by: "ada")) }
        return .init(view: view, set: false, files: count(4, 40), onDisk: count(onDisk, onDisk * 10), goes: count(goes, goes * 10),
                     stays: stays, archived: archived, archivedFiles: count(archived ? 1 : 0), archivedConditions: archived ? ["Takes 12 hours"] : [])
    }

    /// Worth: archived copies as the only ones left take the vault's exact name, also for a folder that was set before its
    /// tier became an archive; what is set with everything it needs asks for nothing.
    @Test func archivedCopiesNeedAnAgreement() throws {
        #expect(ServerBucketOnlyPlan([]) == nil)
        let plain = try #require(ServerBucketOnlyPlan([Self.bucketOnly()]))
        #expect(!plain.needsConsent && !plain.isSet && plain.isConfirmed(typed: "", vaultName: "Photos"))
        #expect(plain.afterOpening.contains("a day"))

        let archived = try #require(ServerBucketOnlyPlan([Self.bucketOnly(archived: true), Self.bucketOnly("/b", archived: true)]))
        #expect(archived.needsConsent && archived.archivedConditions == ["Takes 12 hours"] && archived.afterOpening.contains("a week"))
        #expect(!archived.isConfirmed(typed: "photos", vaultName: "Photos") && archived.isConfirmed(typed: "Photos", vaultName: "Photos"))

        #expect(try #require(ServerBucketOnlyPlan([Self.bucketOnly(setting: "bucket", own: true)])).isSet)
        let later = try #require(ServerBucketOnlyPlan([Self.bucketOnly(setting: "bucket", own: true, archived: true)]))
        #expect(!later.isSet && later.needsConsent)
        let agreed = try #require(ServerBucketOnlyPlan([Self.bucketOnly(setting: "bucket", own: true, agreed: true, archived: true)]))
        #expect(agreed.isSet && !agreed.needsConsent && agreed.agreedBy == "ada")
        #expect(!ServerSpacePlan.onlyInBucket(agreed).canStart && !ServerSpacePlan.onlyInBucket(later).takesAJob)
    }

    /// Worth: how much goes and what waits is said as it is, never as if everything went at once.
    @Test func onlyInTheBucketSaysWhatWaits() throws {
        let plan = try #require(ServerBucketOnlyPlan([Self.bucketOnly(goes: 1, stays: [
            .init(reason: "not_uploaded", text: "", remote: "b2", files: 1, bytes: 10, paths: []),
            .init(reason: "opened_lately", text: "", files: 1, bytes: 20, paths: []),
        ])]))
        #expect(plan.headline.contains("3 files") && plan.headline.hasSuffix("and 1 of them can go with the next check."))
        #expect(plan.stays.map(\.text) == ["Opened or downloaded lately, so it stays a while", "Bucket “b2” doesn't have the current content yet"])
        #expect(try #require(ServerBucketOnlyPlan([Self.bucketOnly(goes: 0)])).headline.hasSuffix("and can't go yet."))
        #expect(try #require(ServerBucketOnlyPlan([Self.bucketOnly(onDisk: 0, goes: 0)])).headline == "None of it is on the server's disk now.")
    }

    /// Worth: looking changes nothing, only the items that need it are set, and the vault's name goes along only where
    /// archived copies were agreed to.
    @MainActor @Test func settingItSendsTheAgreementOnlyWhereItIsNeeded() async throws {
        let node = ScriptedNode()
        let queries = NodeQueries(transport: node, clock: ManualClock())
        node.answer("fs.bucket_only.set") { payload in
            let report = payload["path"] == "/tapes" ? Self.bucketOnly(archived: true)
                : payload["path"] == "/set" ? Self.bucketOnly("/set", setting: "bucket", own: true) : Self.bucketOnly("/films")
            return .ok(Self.json(Ws.Fs.BucketOnly.Set.Response(report: report)))
        }
        guard case .onlyInBucket(let plan) = try await ServerSpacePlan.load(.onlyInBucket, vaultID: 7, paths: ["/tapes", "/set", "/films"],
                                                                            on: queries) else { return #expect(Bool(false)) }
        #expect(node.payloads(of: "fs.bucket_only.set").allSatisfy { $0["apply"] == nil })
        #expect(await ServerSpaceRun.onlyInBucket(plan, archivedConfirmed: "Photos", vaultID: 7, on: queries) == nil)
        #expect(node.payloads(of: "fs.bucket_only.set").dropFirst(3) == [
            ["vault_id": 7, "path": "/tapes", "apply": true, "archived_ok": true, "confirm": "Photos"],
            ["vault_id": 7, "path": "/films", "apply": true],
        ])
        node.answer("fs.bucket_only.set") { _ in .refuse("Not in this vault.", code: "bucket_only_unavailable") }
        #expect(await ServerSpaceRun.onlyInBucket(plan, archivedConfirmed: "Photos", vaultID: 7, on: queries) == "Not in this vault.")
    }

    /// Worth: a job is described as what it is, never as another kind, and never past its end.
    @Test func aJobSaysWhatItDoes() {
        #expect(ServerSpaceJob(Self.job()).title == "Getting “tapes” onto the server")
        #expect(ServerSpaceJob(Self.job(kind: "free", path: "/")).title == "Freeing the server's disk of the whole vault")
        #expect(ServerSpaceJob(Self.job(kind: "polish")).title == "Working on “tapes”")
        #expect(ServerSpaceJob(Self.job(done: 9)).share == 1 && ServerSpaceJob(Self.job(done: 1)).share == 0.25)
        #expect(ServerSpaceJob(running: Self.job(finished: true)) == nil && ServerSpaceJob(running: nil) == nil)
    }

    // MARK: The vault's space

    private static func status(limit: Int64? = nil, checked: Int64? = nil, stays: [String] = [],
                               cannot: String? = nil) -> WsModel.FsLocalStatus {
        .init(cannot: cannot.map { .init(reason: $0, text: "the server's words") }, files: count(10, 1000),
              onDisk: count(4, 400), kept: count(1, 100), limitBytes: limit,
              checked: checked.map { .init(at: "2026-12-20T10:00:00Z", onDiskBytes: $0,
                                           stays: stays.map { .init(reason: $0, files: 1, bytes: 10) }) })
    }

    /// Worth: the limit is only "met" by the server's own check, files still on their way aren't a problem, and one
    /// that can't be met says why.
    @Test func theLimitSaysWhereItStands() {
        #expect(ServerSpaceLimit(Self.status()) == .none)
        #expect(ServerSpaceLimit(Self.status(limit: 500)) == .unchecked)
        #expect(ServerSpaceLimit(Self.status(limit: 500, checked: 500)) == .met)
        #expect(ServerSpaceLimit(Self.status(limit: 500, checked: 620)) == .waiting(over: 120))
        guard case .unmet(120, let stays) = ServerSpaceLimit(Self.status(limit: 500, checked: 620, stays: ["kept"])) else {
            Issue.record("not unmet")
            return
        }
        #expect(stays.map(\.text) == ["Kept on the server by a setting"])
        let usage = ServerSpaceUsage(Self.status(cannot: "mirrored"))
        #expect(usage.neverFrees && usage.share == 0.4 && usage.nothingCanGo?.contains("another server") == true)
        #expect(!ServerSpaceUsage(Self.status(cannot: "busy")).neverFrees)
    }

    /// Worth: a vault that keeps its files isn't shown as one where nothing can go, says how far the exceptions are, and a
    /// lost file is said first.
    @Test func aVaultThatKeepsItsFilesShowsItsExceptions() throws {
        var status = Self.status(cannot: "not_cache")
        #expect(ServerSpaceUsage(status).neverFrees)
        status.vaultKeeps = "unless_set"
        status.bucketOnly = .init(files: Self.count(5, 500), leaving: Self.count(2, 200), lastRun: .init(
            at: "2026-12-20T10:00:00Z", freed: Self.count(1), left: Self.count(0),
            stays: [.init(reason: "previews", text: "", files: 2, bytes: 200, waits: true)]))
        status.lost = Self.count(1, 10)
        let usage = ServerSpaceUsage(status)
        #expect(usage.keepsTheRest && !usage.neverFrees && usage.nothingCanGo == nil && usage.lostText?.hasPrefix("1 file") == true)
        let set = try #require(usage.bucketOnly)
        #expect(set.text.contains("2 files") && set.stays.map(\.text) == ["Its preview is still being made"])
        status.bucketOnly?.unavailable = "It is mirrored."
        #expect(ServerSpaceUsage(status).neverFrees && ServerSpaceUsage(status).nothingCanGo == "It is mirrored.")
    }

    /// Worth: an empty or zero limit is never sent (0 would free everything), "remove" sends null, and an untouched
    /// form sends nothing.
    @Test func aLimitIsAlwaysASize() {
        var draft = ServerSpaceLimitDraft(limit: 700 << 30)
        #expect(draft.amount == "700" && draft.unit == .gib && !draft.isChanged && draft.payload(vaultID: 7) == nil)
        for text in ["", "0", "-1", "lots"] {
            draft.amount = text
            #expect(draft.problem != nil && draft.payload(vaultID: 7) == nil)
        }
        draft.amount = "1.5"
        draft.unit = .tib
        #expect(Self.json(draft.payload(vaultID: 7)) == ["id": 7, "local_limit_bytes": .integer(3 << 39)])
        #expect(Self.json(ServerSpaceLimitDraft.removal(vaultID: 7)) == ["id": 7, "local_limit_bytes": .null])
        #expect(!ServerSpaceLimitDraft(limit: nil).isChanged)
    }

    /// Worth: a copy in a state this version doesn't know is never called up to date, and a file without the server's
    /// word about its disk shows no section at all.
    @Test func aFilesPlacesAreTheServersWord() {
        func entry(onDisk: Bool?, kept: Bool? = nil, _ copies: (String, String?)...) -> WsModel.FsEntryBase {
            .init(id: 1, name: "a", path: "/a", absPath: "", sizeBytes: 1, isHidden: false, isSystem: false, createdAt: "",
                  updatedAt: "", metadataVersion: "m1-0", onDisk: onDisk, kept: kept,
                  remotes: copies.enumerated().map { .init(id: Int64($0), name: "b\($0)", state: $1.0, verified: true, archive: $1.1) })
        }
        #expect(FileWhereabouts(entry(onDisk: nil)) == nil)
        let places = FileWhereabouts(entry(onDisk: false, kept: true, ("current", "readable"), ("current", "archived"),
                                           ("behind", nil), ("teleported", nil), ("current", "thawing_out")))?.places
        #expect(places?.map(\.text) == ["No, though it is to be kept", "Up to date", "Up to date, archived",
                                        "Has an older version", "teleported", "Up to date, thawing out"])
        #expect(places?.filter { $0.tone == .good }.map(\.id) == ["bucket-0"])
        var going = entry(onDisk: true)
        going.localSetting = "bucket"
        #expect(FileWhereabouts(going)?.places.first?.text == "Yes, for now")
        var view = Self.view()
        #expect(FileWhereabouts.leavingNote(view).hasSuffix("once the buckets are proven to have it."))
        view.stays = [.init(reason: "open", text: "", files: 1, bytes: 1, paths: [])]
        #expect(FileWhereabouts.leavingNote(view).hasSuffix("For now it stays: Open right now."))
        for state in WsModel.FsRemoteCopy.State.allValues {
            #expect(FileWhereabouts.state(.init(id: 1, name: "b", state: state, verified: true)).1 != .plain, "\(state) has no words")
        }
    }
}
