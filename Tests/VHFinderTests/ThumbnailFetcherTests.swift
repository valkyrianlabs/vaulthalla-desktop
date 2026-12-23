import Foundation
import Synchronization
import Testing
import VHFinder
import VHPreview
import VHReplica
import VHTransport

/// Finder's thumbnails of files that are only on the node (``ThumbnailFetcher``), against in-memory answers for
/// `/preview/batch` and `/preview`. No real waits: pending renders are waited for through an injected sleep.
///
/// Worth: catches a size the node never reports ready (Desktop 0.12.0 asked for twice the points, e.g. 280 px, which
/// stays `queued` for good, so Finder never showed a thumbnail), a refusal or an unreachable node turned into an alert
/// instead of the file's icon, a freshly added file answered "no thumbnail" (which the system keeps until the file
/// changes) while its render is a second away, unbounded image requests, and work that goes on after the system
/// cancelled the request.
@Suite struct ThumbnailFetcherTests {
    /// The node: statuses by path (a list consumed one per ask, the last repeating), images by path.
    final class Node: Sendable {
        struct State {
            var statuses: [String: [VaultLanes.ThumbnailStatus]] = [:]
            var images: [String: [ThumbnailFetcher.Image]] = [:]
            /// The size the node says it has ready.
            var readySize: Int?
            var statusFails = false
            var batches: [Int] = []
            var imageAsks: [String] = []
            var sizes: Set<Int> = []
            var running = 0
            var mostRunning = 0
            var slept: [Duration] = []
            /// The system cancels the request while a pending render is waited for.
            var cancelInSleep = false
        }

        let state: Mutex<State>
        let gate: Gate?

        init(gate: Gate? = nil, _ setup: (inout State) -> Void = { _ in }) {
            self.gate = gate
            var initial = State()
            setup(&initial)
            state = Mutex(initial)
        }

        func fetcher(_ configure: (inout ThumbnailFetcher.Configuration) -> Void = { _ in }) -> ThumbnailFetcher {
            var configuration = ThumbnailFetcher.Configuration()
            configure(&configuration)
            return ThumbnailFetcher(configuration: configuration, status: { items, size throws(FinderError) in
                try self.status(items, size)
            }, image: { path, size throws(FinderError) in
                try await self.image(path, size)
            }, sleep: { duration in
                if self.state.withLock({ $0.slept.append(duration); return $0.cancelInSleep }) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                try Task.checkCancellation()
            })
        }

        private func status(_ items: [VaultLanes.ThumbnailItem], _ size: Int) throws(FinderError)
            -> [String: VaultLanes.ThumbnailAnswer]
        {
            try state.withLock { (state: inout State) throws(FinderError) in
                state.batches.append(items.count)
                state.sizes.insert(size)
                if state.statusFails { throw FinderError.serverUnreachable("down") }
                var answer: [String: VaultLanes.ThumbnailAnswer] = [:]
                for item in items {
                    guard var queue = state.statuses[item.path], let first = queue.first else { continue }
                    if queue.count > 1 { queue.removeFirst() }
                    state.statuses[item.path] = queue
                    answer[item.key] = .init(first, size: state.readySize)
                }
                return answer
            }
        }

        private func image(_ path: String, _ size: Int) async throws(FinderError) -> ThumbnailFetcher.Image {
            let answer = state.withLock { state -> ThumbnailFetcher.Image in
                state.imageAsks.append(path)
                state.sizes.insert(size)
                state.running += 1
                state.mostRunning = max(state.mostRunning, state.running)
                guard var queue = state.images[path], let first = queue.first else { return .data(Data(path.utf8)) }
                if queue.count > 1 { queue.removeFirst() }
                state.images[path] = queue
                return first
            }
            defer { state.withLock { $0.running -= 1 } }
            if let gate, !(await gate.wait()) { throw .cancelled }
            return answer
        }
    }

    /// Holds every caller until opened; a cancelled caller leaves with false.
    final class Gate: Sendable {
        private let state = Mutex<(open: Bool, waiting: [UUID: CheckedContinuation<Bool, Never>])>((false, [:]))

        func wait() async -> Bool {
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeNow: Bool? = state.withLock { state in
                        if state.open { return true }
                        if Task.isCancelled { return false }
                        state.waiting[id] = continuation
                        return nil
                    }
                    if let resumeNow { continuation.resume(returning: resumeNow) }
                }
            } onCancel: {
                state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(returning: false)
            }
        }

        var waiting: Int { state.withLock { $0.waiting.count } }

        func open() {
            let all = state.withLock { state in
                state.open = true
                defer { state.waiting = [:] }
                return Array(state.waiting.values)
            }
            for continuation in all { continuation.resume(returning: true) }
        }
    }

    final class Answers: Sendable {
        private let state = Mutex<[(String, Data?)]>([])
        var all: [(String, Data?)] { state.withLock { $0 } }
        var byKey: [String: Data?] { Dictionary(all.map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first }) }
        func add(_ key: String, _ data: Data?) { state.withLock { $0.append((key, data)) } }
    }

    static func files(_ paths: [String]) -> [ThumbnailFetcher.File] {
        paths.map { .init(key: "k" + $0, path: $0) }
    }

    // MARK: Sizes

    @Test func askedSizeIsTheSmallestStandardRenderCoveringIt() {
        #expect(PreviewContract.thumbnailSizes == [128, 256, 512])
        #expect(PreviewContract.thumbnailSize(covering: 1) == 128)
        #expect(PreviewContract.thumbnailSize(covering: 128) == 128)
        #expect(PreviewContract.thumbnailSize(covering: 129) == 256)
        #expect(PreviewContract.thumbnailSize(covering: 280) == 512)
        #expect(PreviewContract.thumbnailSize(covering: 4096) == 512)
    }

    // MARK: Answers

    @Test func readyFilesGetTheNodesRenderAndTheRestNoThumbnailWithoutError() async {
        let node = Node { state in
            state.statuses = ["/a.jpg": [.ready], "/b.mov": [.unsupported], "/c.raw": [.failed], "/d.png": [.missing],
                              "/e.pdf": [.error]]
            state.readySize = 512
        }
        let answers = Answers()
        // "/f.jpg": no answer for it at all, as an older node might do: the image request decides.
        await node.fetcher().fetch(Self.files(["/a.jpg", "/b.mov", "/c.raw", "/d.png", "/e.pdf", "/f.jpg"]),
                                   size: 256, each: answers.add)
        #expect(answers.all.count == 6, "one answer per file: \(answers.all.map(\.0))")
        let got = answers.byKey
        #expect(got["k/a.jpg"] == Data("/a.jpg".utf8))
        #expect(got["k/f.jpg"] == Data("/f.jpg".utf8))
        for key in ["k/b.mov", "k/c.raw", "k/d.png", "k/e.pdf"] { #expect(got[key] == .some(nil), "\(key)") }
        #expect(Set(node.state.withLock { $0.imageAsks }) == ["/a.jpg", "/f.jpg"],
                "only files whose render is there are fetched: any other makes the server read the original")
        // At the size the node has (it may keep others than the standard ones), never a new render.
        #expect(node.state.withLock { $0.sizes } == [256, 512])
    }

    @Test func anUnreachableNodeOrAFailedImageIsNoThumbnail() async {
        let down = Node { $0.statusFails = true }
        let answers = Answers()
        await down.fetcher().fetch(Self.files(["/a.jpg", "/b.jpg"]), size: 128, each: answers.add)
        #expect(answers.all.count == 2 && answers.all.allSatisfy { $0.1 == nil })
        #expect(down.state.withLock { $0.imageAsks }.isEmpty)

        let refused = Node { state in
            state.statuses = ["/a.jpg": [.ready]]
            state.images = ["/a.jpg": [.none]]
        }
        let none = Answers()
        await refused.fetcher().fetch(Self.files(["/a.jpg"]), size: 128, each: none.add)
        #expect(none.all.count == 1 && none.all[0].1 == nil)
    }

    @Test func manyFilesAreAskedInBatchesOfAHundred() async {
        let paths = (0..<250).map { "/p\($0).jpg" }
        let node = Node { state in
            for path in paths { state.statuses[path] = [.unsupported] }
        }
        let answers = Answers()
        await node.fetcher().fetch(Self.files(paths), size: 128, each: answers.add)
        #expect(node.state.withLock { $0.batches } == [100, 100, 50])
        #expect(Set(answers.all.map(\.0)).count == 250 && answers.all.count == 250)
    }

    // MARK: Pending renders

    @Test func aRenderStillQueuedIsAskedAgainUntilReadyThenGivenUp() async {
        let node = Node { state in
            state.statuses = ["/new.jpg": [.queued, .queued, .ready], "/slow.mov": [.queued]]
        }
        let answers = Answers()
        await node.fetcher().fetch(Self.files(["/new.jpg", "/slow.mov"]), size: 256, each: answers.add)
        let got = answers.byKey
        #expect(got["k/new.jpg"] == Data("/new.jpg".utf8), "a render seconds away still reaches Finder")
        #expect(got["k/slow.mov"] == .some(nil), "one never finished is no thumbnail, answered once")
        #expect(answers.all.count == 2)
        let state = node.state.withLock { $0 }
        #expect(state.slept == ThumbnailFetcher.Configuration().pendingDelays, "bounded: \(state.slept)")
        #expect(state.batches == [2, 2, 2, 1, 1], "only the pending files are asked again: \(state.batches)")
    }

    @Test func anImageTheNodeIsStillMakingIsAskedForAgain() async {
        let node = Node { state in
            state.statuses = ["/raw.cr3": [.ready]]
            state.images = ["/raw.cr3": [.pending, .data(Data([0xFF, 0xD8]))]]
        }
        let answers = Answers()
        await node.fetcher().fetch(Self.files(["/raw.cr3"]), size: 512, each: answers.add)
        #expect(answers.all.count == 1 && answers.all[0].1 == Data([0xFF, 0xD8]))
        #expect(node.state.withLock { $0.imageAsks }.count == 2)
    }

    // MARK: Limits

    @Test func imageRequestsAreBounded() async throws {
        let paths = (0..<12).map { "/p\($0).jpg" }
        let gate = Gate()
        let node = Node(gate: gate) { state in
            for path in paths { state.statuses[path] = [.ready] }
        }
        let answers = Answers()
        let fetching = Task { await node.fetcher().fetch(Self.files(paths), size: 128, each: answers.add) }
        while gate.waiting < 4 { await Task.yield() }
        #expect(node.state.withLock { $0.imageAsks }.count == 4, "no more than four started")
        gate.open()
        await fetching.value
        #expect(node.state.withLock { $0.mostRunning } <= 4)
        #expect(answers.all.count == 12)
    }

    @Test func cancellingStopsAtOnceAndAsksNothingMore() async throws {
        let paths = (0..<12).map { "/p\($0).jpg" }
        let gate = Gate()
        let node = Node(gate: gate) { state in
            for path in paths { state.statuses[path] = [.ready] }
        }
        let answers = Answers()
        let fetching = Task { await node.fetcher().fetch(Self.files(paths), size: 128, each: answers.add) }
        while gate.waiting < 4 { await Task.yield() }
        fetching.cancel()
        await fetching.value
        #expect(node.state.withLock { $0.imageAsks }.count == 4, "nothing started after the cancel")
        #expect(answers.all.isEmpty, "a cancelled request answers nothing: \(answers.all.map(\.0))")
    }

    @Test func cancellingWhileWaitingForAPendingRenderStops() async {
        let node = Node { state in
            state.statuses = ["/new.jpg": [.queued, .ready]]
            state.cancelInSleep = true
        }
        let answers = Answers()
        await Task { await node.fetcher().fetch(Self.files(["/new.jpg"]), size: 128, each: answers.add) }.value
        #expect(answers.all.isEmpty, "cancelled while waiting: nothing answered")
        #expect(node.state.withLock { $0.batches } == [1], "and nothing asked again")
    }
}
