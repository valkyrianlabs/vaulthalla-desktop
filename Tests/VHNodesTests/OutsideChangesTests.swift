import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// "Changed outside Vaulthalla": facts first, no joke about a loss, and a decision that asks once and goes on to the end.
@Suite(.timeLimit(.minutes(1))) struct OutsideChangesTests {
    private static func event(files: Int64 = 14, changed: Int64 = 12, deleted: Int64 = 2, both: Int64 = 0, kept: Int64 = 14,
                              notHere: Int64 = 0, letGo: Int64 = 0, share: Double? = nil, large: Bool = false, endsAt: Int64? = nil,
                              held: Bool = false, free: Int64? = nil, trashRoom: Int64? = nil) -> WsModel.OutsideEvent {
        .init(id: 1, vaultID: 4, vaultName: "documents", remoteID: 5, remoteName: "r2", provider: "Cloudflare R2", bucket: "b",
              startedAt: 1_795_600_000, lastAt: 1_795_600_100, files: files, changed: changed, deleted: deleted, both: both,
              keptFiles: kept, keptBytes: 1_200_000_000, notHere: notHere, notFetched: 0, letGo: letGo, share: share, large: large,
              endsAt: endsAt, held: held, limitBytes: 25_000_000_000, canHold: true, mayDecide: true,
              freeBytes: free, trashRoomBytes: trashRoom)
    }

    private static func file(now: String = "bucket", state: String = "kept", between: Int64 = 0) -> WsModel.OutsideFiles.File {
        .init(id: 1, path: "/a.txt", what: "changed", now: now, state: state, inBetween: between)
    }

    @Test func aSmallEventIsToldWithAWink() {
        let event = Self.event()
        #expect(OutsideText.headline(event) == "14 files changed in this bucket, and it wasn’t us.")
        #expect(OutsideText.facts(event).hasPrefix("12 have new content and 2 were deleted. We followed along and kept your versions: 1.2"))
        #expect(OutsideText.facts(event).hasSuffix("They stay until you decide, or until this server needs the room."))
        #expect(OutsideText.jab(event) != nil)
        #expect(OutsideText.deadline(event, clock: .init()) == nil)
    }

    @Test func aLargeLossHasNoJoke() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_795_600_000)
        let event = Self.event(files: 512, changed: 0, deleted: 512, kept: 512, share: 41.4, large: true, endsAt: 1_795_600_000 + 86_400)
        #expect(OutsideText.headline(event) == "512 files were deleted in this bucket, not through Vaulthalla. That is 41% of this vault.")
        #expect(OutsideText.facts(event).hasPrefix("Your versions are still here"))
        #expect(OutsideText.jab(event) == nil)
        let line = try #require(OutsideText.deadline(event, clock: .init(), now: now, calendar: calendar))
        #expect(line.hasPrefix("Decide tomorrow before "))
        #expect(OutsideText.deadline(Self.event(kept: 0, endsAt: 1), clock: .init()) == nil, "nothing is kept that could end")
    }

    @Test func theRoomItTakesIsSaidBefore() {
        #expect(OutsideText.room(Self.event()).isEmpty)
        #expect(OutsideText.room(Self.event(endsAt: 1, free: 9_000_000_000)) == "Kept until you decide, they take 1.2 GB on this server. It has 9 GB free.")
        #expect(OutsideText.room(Self.event(trashRoom: 400_000_000)) == "The trash can take only 400 MB of the 1.2 GB: if you keep the changes, the rest is gone.")
        #expect(OutsideText.room(Self.event(trashRoom: 0)).hasPrefix("The trash has no room"))
        #expect(OutsideText.room(Self.event(kept: 0, trashRoom: 0)).isEmpty)
    }

    @Test func whatIsMissingIsSaid() {
        #expect(OutsideText.missing(Self.event(notHere: 1, letGo: 2)) == [
            "1 file was only in the bucket, so there was nothing here to keep.",
            "2 of your versions had to make room. The bucket’s version stands there."])
        #expect(OutsideText.facts(Self.event(files: 1, changed: 1, deleted: 0, kept: 0)) == "There is no earlier version of them on this server.")
        #expect(OutsideText.note(Self.file()) == nil)
        #expect(OutsideText.note(Self.file(between: 2)) == "2 more versions from the bucket in between.")
        #expect(OutsideText.canTakeTheBuckets(Self.file(now: "server")))
        #expect(!OutsideText.canTakeTheBuckets(Self.file(now: "server", state: "let_go")))
        #expect(OutsideText.note(Self.file(state: "a new word")) == nil)
    }

    private final class Script: NodeTransport {
        let sent = Mutex<[Ws.Sync.Outside.Decide.Payload]>([])
        let answers: @Sendable (Ws.Sync.Outside.Decide.Payload, Int) -> Result<WsModel.OutsideResult, WsError>
        init(_ answers: @escaping @Sendable (Ws.Sync.Outside.Decide.Payload, Int) -> Result<WsModel.OutsideResult, WsError>) { self.answers = answers }

        func send<R: WsRequest>(_ request: R.Type, payload: R.Payload) async throws(WsError) -> R.Response {
            guard let asked = payload as? Ws.Sync.Outside.Decide.Payload else { throw .error("not scripted") }
            let round = sent.withLock { $0.append(asked); return $0.count }
            let result = try answers(asked, round).get()
            guard let answer = Ws.Sync.Outside.Decide.Response(result: result) as? R.Response else { throw .error("not scripted") }
            return answer
        }
    }

    private static func result(_ files: Int64, left: Int64 = 0, errors: [String] = []) -> WsModel.OutsideResult {
        .init(files: files, back: files, noVersion: 0, failed: Int64(errors.count), errors: errors.map { .init(path: $0, error: "no") }, left: left)
    }

    @MainActor @Test func aLongDecisionGoesOnWithTheRestAndIsConfirmedOnce() async throws {
        let script = Script { payload, round in
            if payload.confirm != .value(true) { return .failure(.needsConfirmation(code: "outside_upload", message: "This uploads 4 files.")) }
            return .success(round == 2 ? Self.result(1, left: 2, errors: ["/b"]) : Self.result(2))
        }
        let decider = OutsideDecider(queries: NodeQueries(transport: script))
        await decider.decide(7, ids: [1, 2, 3, 4], .mine)
        let question = try #require(decider.question)
        #expect(question.message == "This uploads 4 files.")
        #expect(decider.outcome.isEmpty)
        await decider.accept(question)
        #expect(script.sent.withLock { $0.map(\.ids) } == [.value([1, 2, 3, 4]), .value([1, 2, 3, 4]), .value([3, 4])])
        #expect(decider.outcome == ["3 files: your version is back. What it replaced is in the trash.", "/b: no"])
        #expect(decider.question == nil && decider.running == nil && decider.error == nil)
    }

    @MainActor @Test func allOfAnEventSaysOnceWhatFailed() async {
        let script = Script { _, round in .success(round == 1 ? Self.result(5, left: 3, errors: ["/b"]) : Self.result(3, errors: ["/b"])) }
        let decider = OutsideDecider(queries: NodeQueries(transport: script))
        await decider.decide(7, .keep)
        #expect(script.sent.withLock { $0.map(\.ids) } == [nil, nil])
        #expect(decider.outcome == ["8 files: the change stays. Your versions are in the trash now, as far as they fit there.", "/b: no"])
    }

    @MainActor @Test func whatWasDecidedBeforeAFailureIsStillSaid() async {
        let script = Script { _, round in round == 1 ? .success(Self.result(5, left: 3)) : .failure(.timeout) }
        let decider = OutsideDecider(queries: NodeQueries(transport: script))
        await decider.decide(7, .keep)
        #expect(decider.error != nil)
        #expect(decider.outcome.first?.hasPrefix("5 files") == true)
    }
}
