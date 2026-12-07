import Foundation
import Synchronization
import Testing
import VHCore
@testable import VHTransport

/// Streaming previews (#136): ranges of an original or a transcode into memory, the transcode's readiness, and the
/// wait for it.
@Suite struct MediaLanesTests {
    static let blob = Data((0..<10_000).map { UInt8(($0 * 17 + 3) % 251) })

    /// A `serve()`-like answer for any bounded range of `body`.
    static func ranged(_ request: HTTPTestServer.Request, body: Data = blob, etag: String = "\"g1\"",
                       type: String = "video/quicktime") -> HTTPTestServer.Response {
        guard let range = request.header("Range") else {
            return .init(status: 200, headers: ["ETag": etag, "Content-Type": type], body: body)
        }
        let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
        let start = bounds[0], end = min(bounds[1], body.count - 1)
        return .init(status: 206, headers: ["ETag": etag, "Content-Type": type,
                                            "Content-Range": "bytes \(start)-\(end)/\(body.count)"],
                     body: body[start...end])
    }

    private static func lanes(_ node: MemoryNode) throws -> VaultLanes {
        VaultLanes(transfers: try node.transfers(timeout: .seconds(2)))
    }

    /// Worth: a range of the original or of a transcode asks the right route with a bounded Range and reads the
    /// whole length from Content-Range; a refused conversion surfaces as the node's reason, not a generic failure.
    @Test func readsRangesOfOriginalsAndTranscodes() async throws {
        let server = MemoryNode.start { request in
            if request.target.contains("kind=transcode-h264-720"), request.target.contains("broken") {
                return .init(status: 503, headers: ["Content-Type": "application/json"],
                             body: Data(#"{"status":"unavailable","code":"converter_unavailable","helper":"vaulthalla-preview-media"}"#.utf8))
            }
            return Self.ranged(request)
        }
        defer { server.stop() }
        let lanes = try Self.lanes(server)
        defer { lanes.invalidate() }

        let chunk = try await lanes.mediaRange(vaultID: 2, path: "/v/a b.mov", source: .original, range: 100...199)
        #expect(chunk.data == Self.blob[100...199])
        #expect(chunk.total == Int64(Self.blob.count) && chunk.etag == "\"g1\"")
        #expect(server.requests.last?.target == "/download/content?vault_id=2&path=/v/a%20b.mov&disposition=inline")
        #expect(server.requests.last?.header("Range") == "bytes=100-199")

        _ = try await lanes.mediaRange(vaultID: 2, path: "/v/a.mkv", source: .derived("transcode-h264-720"), range: 0...9)
        #expect(server.requests.last?.target == "/preview/derived?vault_id=2&path=/v/a.mkv&kind=transcode-h264-720")

        await #expect(throws: TransferError.status(503, "This node can't convert files for playback: the optional vaulthalla-preview-media package isn't installed on it.")) {
            _ = try await lanes.mediaRange(vaultID: 2, path: "/v/broken.mkv", source: .derived("transcode-h264-720"),
                                           range: 0...9)
        }
    }

    /// Worth: every answer of `/preview/derived` maps to the state the player acts on (wait, play, or the final
    /// reason); a misread 202 or 503 would either spin forever or give up on a conversion that is coming.
    @Test func readsDerivedStates() {
        let json = { (text: String) in Data(text.utf8) }
        typealias State = VaultLanes.DerivedState
        #expect(State(status: 206, body: Data(), retryAfter: nil) == .ready)
        #expect(State(status: 202, body: json(#"{"status":"queued"}"#), retryAfter: "3") == .queued(retryAfter: 3))
        #expect(State(status: 503, body: json(#"{"status":"busy","code":"busy"}"#), retryAfter: "2") == .busy(retryAfter: 2))
        #expect(State(status: 503, body: json(#"{"code":"converter_unavailable","helper":"x"}"#), retryAfter: nil)
            == .unavailable(helper: "x"))
        #expect(State(status: 422, body: json(#"{"code":"conversion_failed","reason":"bad moov"}"#), retryAfter: nil)
            == .failed(reason: "bad moov"))
        #expect(State(status: 415, body: Data(), retryAfter: nil) == .unsupported)
        #expect(State(status: 403, body: Data(), retryAfter: nil) == nil)
        #expect(State.queued(retryAfter: 3).failure == nil && State.unsupported.failure != nil)
        // A thumbnail the node is still rendering is pending, a refusal is final.
        #expect(TransferError.status(202, "").isPreviewPending && TransferError.busy.isPreviewPending)
        #expect(!TransferError.status(415, "").isPreviewPending && !TransferError.notFound.isPreviewPending)
    }

    /// Worth: the wait for a transcode honours Retry-After, backs off, stops at its limit with a message instead of
    /// polling forever, and ends at once on a final answer. Time passes only through the injected sleep.
    @Test func pollsUntilReadyOrGivesUp() async throws {
        let slept = Mutex<[Duration]>([])
        let answers = Mutex<[VaultLanes.DerivedState]>([.queued(retryAfter: 5), .busy(retryAfter: nil), .queued(retryAfter: nil), .ready])
        let schedule = PreviewPoll.Schedule(first: .seconds(1), cap: .seconds(10), limit: .seconds(60))
        let attempt = { () throws(TransferError) -> PreviewPoll.Step<Bool> in
            let state = answers.withLock { $0.removeFirst() }
            if let failure = state.failure { throw failure }
            return state == .ready ? .done(true) : .wait(after: state.retryAfter)
        }
        let ready = try await PreviewPoll.run(schedule, sleep: { pause in slept.withLock { $0.append(pause) } },
                                              attempt: attempt)
        #expect(ready)
        #expect(slept.withLock { $0 } == [.seconds(5), .seconds(1.5), .seconds(2.25)])

        // Forever queued: gives up once the next wait would pass the limit.
        let count = Mutex(0)
        await #expect(throws: TransferError.status(504, "The node is still preparing this file. Try again later.")) {
            _ = try await PreviewPoll.run(schedule, sleep: { _ in }) { () throws(TransferError) -> PreviewPoll.Step<Bool> in
                count.withLock { $0 += 1 }
                return .wait(after: nil)
            }
        }
        #expect(count.withLock { $0 } < 20)

        // A final answer ends it without waiting.
        answers.withLock { $0 = [.unavailable(helper: nil)] }
        slept.withLock { $0 = [] }
        await #expect(throws: TransferError.self) {
            _ = try await PreviewPoll.run(schedule, sleep: { pause in slept.withLock { $0.append(pause) } },
                                          attempt: attempt)
        }
        #expect(slept.withLock { $0 }.isEmpty)
    }

    /// Worth: the player's reads come back byte-exact across block edges, overlapping reads share one fetch per block,
    /// the length comes from the first answer, and a file that changes mid-stream stops playback instead of mixing
    /// two versions.
    @Test func readerStreamsAlignedBlocks() async throws {
        let fetched = Mutex<[ClosedRange<Int64>]>([])
        let etag = Mutex("\"g1\"")
        let reader = MediaRangeReader(blockSize: 1000, keep: 3) { range throws(TransferError) in
            fetched.withLock { $0.append(range) }
            let end = min(Int(range.upperBound), Self.blob.count - 1)
            return .init(data: Self.blob[Int(range.lowerBound)...end], total: Int64(Self.blob.count),
                         etag: etag.withLock { $0 }, contentType: "video/mp4")
        }
        let info = try await reader.info()
        #expect(info.length == 10_000 && info.contentType == "video/mp4")

        let collected = Mutex(Data())
        try await reader.read(from: 950, through: 2049) { data in collected.withLock { $0.append(data) } }
        #expect(collected.withLock { $0 } == Self.blob[950...2049])
        #expect(fetched.withLock { $0 } == [0...999, 1000...1999, 2000...2999])

        // Two overlapping reads of an uncached block: one fetch.
        async let first: Void = reader.read(from: 5000, through: 5100) { _ in }
        async let second: Void = reader.read(from: 5050, through: 5500) { _ in }
        _ = try await (first, second)
        #expect(fetched.withLock { $0.filter { $0 == 5000...5999 }.count } == 1)

        // The tail block is clamped to the length; reading to the end stops there.
        let tail = Mutex(Data())
        try await reader.read(from: 9990, through: nil) { data in tail.withLock { $0.append(data) } }
        #expect(tail.withLock { $0 } == Self.blob[9990...])
        #expect(fetched.withLock { $0.last } == 9000...9999)

        etag.withLock { $0 = "\"g2\"" }
        await #expect(throws: TransferError.preconditionFailed(currentVersion: "\"g2\"")) {
            try await reader.read(from: 7000, through: 7001) { _ in }
        }
    }
}
