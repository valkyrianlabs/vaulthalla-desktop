import Foundation
import Synchronization
import Testing
import VHCore
@testable import VHTransport

/// Files that are only in the vault's buckets, against the device listener in memory: the server answers nothing until
/// it has the whole file, so a silent answer isn't a failure while it says `arriving`.
@Suite struct OnServerTests {
    /// A server that gets the file when it is asked for a byte: `arriving` for `polls` HEADs, then there.
    private final class Bucket: Sendable {
        struct State {
            var presence = "no"
            var polls = 2
            /// How often a download ends without the file.
            var failures = 0
            var waits: [Duration] = []
        }
        let state: Mutex<State>
        init(_ setup: (inout State) -> Void = { _ in }) {
            var initial = State()
            setup(&initial)
            state = Mutex(initial)
        }

        func answer(_ request: HTTPTestServer.Request) -> HTTPTestServer.Response {
            state.withLock { state in
                if request.method == "HEAD" {
                    defer {
                        if state.presence == "arriving" {
                            state.polls -= 1
                            if state.polls <= 0 {
                                state.presence = state.failures > 0 ? "no" : "yes"
                                state.failures -= 1
                                state.polls = 1
                            }
                        }
                    }
                    return .init(status: 200, headers: ["X-Vaulthalla-On-Server": state.presence])
                }
                if state.presence == "yes" { return ContentLanesTests.serveRange(request) }
                state.presence = "arriving"
                return .init(status: 0, delay: .seconds(60))
            }
        }

        /// The requests' own time runs out at once: `MemoryNode` holds an answer until its request ends.
        func lanes(_ node: MemoryNode) throws -> VaultLanes {
            var lanes = VaultLanes(transfers: try node.transfers(timeout: .milliseconds(30)))
            lanes.features.bucketFetch = true
            lanes.policy.retries = 0
            lanes.sleep = { duration in self.state.withLock { $0.waits.append(duration) } }
            return lanes
        }
    }

    /// Worth: waiting starts exactly one download on the server, outlives the request that started it, and ends when
    /// the file is there.
    @Test func waitsUntilTheServerHasTheFile() async throws {
        let bucket = Bucket()
        let node = MemoryNode.start { bucket.answer($0) }
        defer { node.stop() }
        let lanes = try bucket.lanes(node)
        defer { lanes.invalidate() }
        let said = Mutex(0)
        #expect(try await lanes.waitUntilOnServer(vaultID: 3, path: "/big.mov") { said.withLock { $0 += 1 } })
        #expect(node.requests.map(\.method) == ["HEAD", "GET", "HEAD", "HEAD", "HEAD"])
        #expect(node.requests[1].header("Range") == "bytes=0-0" && said.withLock { $0 } == 1)
        #expect(bucket.state.withLock { $0.waits } == [.seconds(3), .seconds(3), .seconds(3)])
        // There already: one HEAD and no download.
        #expect(try await !lanes.waitUntilOnServer(vaultID: 3, path: "/big.mov"))
        #expect(node.requests.count == 6)
    }

    /// Worth: a server that never says where a file is keeps today's behaviour, and one whose download keeps failing
    /// isn't asked forever (each start may cost the owner money).
    @Test func neverStartsWithoutAnEnd() async throws {
        let older = MemoryNode.start()
        defer { older.stop() }
        let old = VaultLanes(transfers: try older.transfers())
        defer { old.invalidate() }
        #expect(try await old.presence(vaultID: 3, path: "/a") == nil)
        #expect(try await !old.waitUntilOnServer(vaultID: 3, path: "/a"))
        #expect(older.requests.allSatisfy { $0.method == "HEAD" })

        let bucket = Bucket { $0.failures = 99 }
        let node = MemoryNode.start { bucket.answer($0) }
        defer { node.stop() }
        let lanes = try bucket.lanes(node)
        defer { lanes.invalidate() }
        await #expect(throws: TransferError.bucketFetch(.failed)) {
            try await lanes.waitUntilOnServer(vaultID: 3, path: "/big.mov")
        }
        #expect(node.requests.count { $0.method == "GET" } == VaultLanes.mostStarts)
    }

    /// Worth: a server out of reach while it downloads is asked again, but not without end, so the caller can move to
    /// another route (which it does only for `.connection`). Silence is what a dropped route looks like.
    @Test(arguments: [false, true]) func aServerOutOfReachIsAskedAgainAFewTimes(silent: Bool) async throws {
        let heads = Mutex(0)
        let node = MemoryNode.start { request in
            let count = heads.withLock { $0 += 1; return $0 }
            if count == 1 { return .init(status: 200, headers: ["X-Vaulthalla-On-Server": "arriving"]) }
            return silent ? .init(status: 0, delay: .seconds(60)) : .init(status: 0, dropInsteadOfAnswering: true)
        }
        defer { node.stop() }
        var lanes = VaultLanes(transfers: try node.transfers(timeout: silent ? .milliseconds(30) : .seconds(30)))
        lanes.sleep = { _ in }
        defer { lanes.invalidate() }
        do {
            try await lanes.waitUntilOnServer(vaultID: 3, path: "/a")
            Issue.record("it came back")
        } catch {
            guard case .connection = error as? TransferError else { throw error }
        }
        #expect(heads.withLock { $0 } == 2 + VaultLanes.mostLost)
    }

    /// Worth: a large file that is only in a bucket downloads to this Mac (and to Finder) instead of failing after a
    /// minute's silence, without using up the retries meant for failures.
    @Test func aDownloadOutlastsTheServersOwn() async throws {
        let bucket = Bucket()
        let node = MemoryNode.start { bucket.answer($0) }
        defer { node.stop() }
        let lanes = try bucket.lanes(node)
        defer { lanes.invalidate() }
        let folder = FileManager.default.temporaryDirectory.appending(path: "vh-onserver-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = folder.appending(path: "big.bin")
        let length = try await lanes.download(vaultID: 3, path: "/big.bin", isDirectory: false, to: file, progress: { _, _ in })
        #expect(length == Int64(ContentLanesTests.blob.count))
        #expect(try Data(contentsOf: file) == ContentLanesTests.blob)
        #expect(node.requests.map(\.method) == ["GET", "HEAD", "HEAD", "HEAD", "GET"])

        // A part of it, as Finder asks for.
        bucket.state.withLock { ($0.presence, $0.polls) = ("no", 2) }
        let part = try await lanes.downloadRange(vaultID: 3, path: "/big.bin", range: 0...4095, contentVersion: nil,
                                                 into: folder.appending(path: "part"), acceptWhole: false)
        #expect(part == .partial(offset: 0, length: 4096, total: length, etag: ContentLanesTests.etag))
    }

    /// Worth: each refusal says what is wrong; an archived file was "a file with that name already exists here", and a
    /// spent budget was "busy" and asked again and again.
    @Test func refusalsNameTheReason() {
        func answer(_ status: Int, _ code: String, folder: Bool = false) -> TransferError {
            .answer(status: status, body: Data(#"{"error":"Words.","code":"\#(code)"}"#.utf8), isDirectory: folder)
        }
        #expect(answer(409, "content_archived") == .bucketFetch(.archived))
        #expect(answer(409, "content_archived", folder: true) == .bucketFetch(.archivedInside))
        #expect(answer(507, "fetch_no_space") == .bucketFetch(.noSpace))
        #expect(answer(503, "fetch_budget") == .bucketFetch(.budget))
        #expect(answer(503, "busy") == .busy && answer(409, "conflict") == .alreadyExists)
        #expect(!TransferError.bucketFetch(.budget).isRetryable && !TransferError.bucketFetch(.budget).isPreviewPending)
        let budget = Data(#"{"error":"Words.","code":"fetch_budget"}"#.utf8)
        #expect(VaultLanes.DerivedState(status: 503, body: budget, retryAfter: nil) == nil)
        #expect(VaultLanes.DerivedState(status: 503, body: Data(), retryAfter: nil) == .busy(retryAfter: nil))
    }

    /// Worth: a HEAD has no body, so its status alone must not become another file's name clash.
    @Test func aRefusedHeadSaysWhy() async throws {
        let status = Mutex(409)
        let node = MemoryNode.start { _ in .init(status: status.withLock { $0 }) }
        defer { node.stop() }
        let lanes = VaultLanes(transfers: try node.transfers())
        defer { lanes.invalidate() }
        await #expect(throws: TransferError.bucketFetch(.archived)) { try await lanes.presence(vaultID: 3, path: "/a") }
        await #expect(throws: TransferError.bucketFetch(.archivedInside)) {
            try await lanes.presence(vaultID: 3, path: "/a", isDirectory: true)
        }
        #expect(node.requests.last?.target.hasPrefix("/download?") == true)
        status.withLock { $0 = 507 }
        await #expect(throws: TransferError.bucketFetch(.noSpace)) { try await lanes.presence(vaultID: 3, path: "/a") }
    }
}
