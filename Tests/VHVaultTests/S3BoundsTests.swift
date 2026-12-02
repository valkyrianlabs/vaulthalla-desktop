import Foundation
import Testing
@testable import VHVaultEngine

/// The store's bound timers on a virtual clock: set by the store, fired by the provider below in deadline order
/// whenever it has nothing else to do. Time passes only here, so a bound of minutes takes no time at all.
final class VirtualTimers: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(at: TimeInterval, order: Int, fire: @Sendable () -> Void)] = []
    private var current: TimeInterval = 0
    private var count = 0

    var now: TimeInterval { lock.withLock { current } }

    /// The store's ``S3BoundTimer``.
    var schedule: S3BoundTimer {
        { [self] delay, fire in
            lock.withLock {
                count += 1
                pending.append((current + delay, count, fire))
            }
        }
    }

    /// Moves the clock to the earliest deadline and fires it; false when none is set.
    func advance() -> Bool {
        let next: (@Sendable () -> Void)? = lock.withLock {
            guard let i = pending.indices.min(by: { (pending[$0].at, pending[$0].order) < (pending[$1].at, pending[$1].order) })
            else { return nil }
            let timer = pending.remove(at: i)
            current = max(current, timer.at)
            return timer.fire
        }
        next?()
        return next != nil
    }
}

/// The provider for the bounds: answers after a delay on ``VirtualTimers``, never answers once the body went out
/// (`silent`), or never connects at all (`unreachable`: no body byte goes out). A task left without an answer moves
/// the clock to each timer in turn; with none left it fails as URLSession does after `Bounds.noProgress`.
final class StubProvider: S3Transport, @unchecked Sendable {
    enum Behaviour { case answer(after: TimeInterval), silent, unreachable }
    let behaviour: Behaviour
    let timers: VirtualTimers
    private let lock = NSLock()
    private var cancels = 0

    init(_ behaviour: Behaviour, timers: VirtualTimers) {
        self.behaviour = behaviour
        self.timers = timers
    }

    /// Tasks the store cancelled (a cut bound closes the connection).
    var cancelled: Int { lock.withLock { cancels } }

    func task(_ request: URLRequest, body: S3Store.Body, sentBody: @escaping @Sendable () -> Void,
              completion: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> any S3TransportTask {
        StubTask(provider: self, url: request.url!, hasBody: { if case .none = body { false } else { true } }(),
                 sentBody: sentBody, completion: completion)
    }

    final class StubTask: S3TransportTask, @unchecked Sendable {
        let provider: StubProvider
        let url: URL
        let hasBody: Bool
        let sentBody: @Sendable () -> Void
        let completion: @Sendable (Data?, URLResponse?, (any Error)?) -> Void
        private let lock = NSLock()
        private var done = false

        init(provider: StubProvider, url: URL, hasBody: Bool, sentBody: @escaping @Sendable () -> Void,
             completion: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) {
            self.provider = provider
            self.url = url
            self.hasBody = hasBody
            self.sentBody = sentBody
            self.completion = completion
        }

        var finished: Bool { lock.withLock { done } }

        func resume() {
            switch provider.behaviour {
            case .answer(let delay):
                if hasBody { sentBody() }
                let url = url
                provider.timers.schedule(delay) { [self] in
                    finish(Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                   headerFields: ["ETag": "\"e1\"", "x-amz-version-id": "v1"]), nil)
                }
            case .silent: if hasBody { sentBody() }
            case .unreachable: break
            }
            while !finished, provider.timers.advance() {}
            finish(nil, nil, URLError(.timedOut))
        }

        func cancel() {
            provider.lock.withLock { provider.cancels += 1 }
            finish(nil, nil, URLError(.cancelled))
        }

        private func finish(_ data: Data?, _ response: URLResponse?, _ error: (any Error)?) {
            guard lock.withLock({ () -> Bool in defer { done = true }; return !done }) else { return }
            completion(data, response, error)
        }
    }
}

/// S3Store's bounds (vl-vaultfmt 0.4.0's store duty, vaulthalla-server's values): the root PUT's total deadline, the
/// connect bound, no total bound on content uploads, and a write cut short reported as "outcome unknown", never
/// "failed". The bounds run on ``VirtualTimers`` against ``StubProvider``: no request waits for real time.
@Suite struct S3BoundsTests {
    let scratch = FileManager.default.temporaryDirectory.appending(path: "vh-bounds-\(UUID().uuidString)")
    let timers = VirtualTimers()

    func store(_ bounds: S3Store.Bounds, _ provider: StubProvider) -> S3Store {
        S3Store(credentials: StaticS3Credentials(accessKeyID: "AKIAEXAMPLE", secret: Data("s".utf8), bucket: "b",
                                                 endpoint: "https://s3.test", region: "r"),
                scratch: scratch, bounds: bounds, transport: provider, schedule: timers.schedule)
    }

    func bounds(connect: TimeInterval = 30, root: TimeInterval = 60, small: TimeInterval? = nil) -> S3Store.Bounds {
        var b = S3Store.Bounds()
        b.connect = connect
        b.rootTotal = root
        b.smallTotal = small
        return b
    }

    /// Worth: catches bounds that drift from the server's values, or a session that gives up on a slow request sooner.
    @Test func theDefaultsAreTheServers() {
        let b = S3Store.Bounds()
        #expect(b.rootTotal == 60 && b.connect == 30 && b.noProgress == 60 && b.smallTotal == nil)
        let s = S3Store(credentials: StaticS3Credentials(accessKeyID: "AKIAEXAMPLE", secret: Data("s".utf8), bucket: "b",
                                                         endpoint: "https://s3.test", region: "r"), scratch: scratch)
        #expect(s.session.configuration.timeoutIntervalForRequest == 60)  // below 1 byte/s for 60 s fails
        #expect(s.transport is URLSessionS3Transport)
    }

    /// Worth: catches a root PUT left running past its deadline (it could land later, below newer roots), not
    /// cancelled, or reported as failed rather than unknown.
    @Test func aRootPutPastItsDeadlineIsCutAndUnknown() throws {
        let provider = StubProvider(.silent, timers: timers)
        let s = store(bounds(connect: 30, root: 0.4), provider)
        let body = Data("root".utf8)
        #expect {
            try body.withUnsafeBytes { try s.put(".vaulthalla/root", $0, condition: .none) }
        } throws: { e in
            guard case .outcomeUnknown(let why)? = e as? StoreError else { return false }
            return why.contains("total")
        }
        #expect(timers.now == 0.4)  // cut at its deadline, not at the connect bound or the session's
        #expect(provider.cancelled == 1)  // the task was cancelled: its connection closes
    }

    /// Worth: catches a write that never connected reported as failed (it may yet reach the provider) or never cut.
    @Test func aWriteThatNeverConnectsIsUnknownNotFailed() throws {
        let provider = StubProvider(.unreachable, timers: timers)
        let s = store(bounds(connect: 0.3, root: 60), provider)
        #expect {
            try Data("segment".utf8).withUnsafeBytes { try s.put(".vaulthalla/seg/x", $0, condition: .none) }
        } throws: { e in
            guard case .outcomeUnknown(let why)? = e as? StoreError else { return false }
            return why.contains("connect")
        }
        #expect(timers.now == 0.3 && provider.cancelled == 1)
    }

    /// Worth: catches a total deadline (the root's or the small requests') applied to a content upload, which would cut
    /// every large file.
    @Test func aContentUploadHasNoTotalDeadline() throws {
        let provider = StubProvider(.answer(after: 1.0), timers: timers)  // later than both totals below
        let s = store(bounds(connect: 5, root: 0.3, small: 0.3), provider)
        let upload = try s.beginContent("o/abc", size: 4)
        try Data("abcd".utf8).withUnsafeBytes { try upload.write($0) }
        #expect(try upload.finish().versionID == "v1")
        #expect(timers.now == 1.0 && provider.cancelled == 0)
    }

    /// Worth: catches a root answered within its deadline reported as anything but the provider's answer.
    @Test func aRootPutAnsweredInTimeSucceeds() throws {
        let provider = StubProvider(.answer(after: 0), timers: timers)
        let s = store(bounds(root: 2), provider)
        let o = try Data("root".utf8).withUnsafeBytes { try s.put(".vaulthalla/root", $0, condition: .none) }
        #expect(o.versionID == "v1" && o.etag == "\"e1\"")
        #expect(provider.cancelled == 0)
    }
}

/// A local URLProtocol that never answers, counting the requests URLSession told to stop.
final class HangingProvider: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stopped: [String] = []

    /// How many requests whose URL contains `marker` (a test's own bucket name) were told to stop.
    static func stops(of marker: String) -> Int { lock.withLock { stopped.filter { $0.contains(marker) }.count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}  // never answers
    override func stopLoading() {
        let url = request.url?.absoluteString ?? ""
        Self.lock.withLock { Self.stopped.append(url) }
    }
}

/// The bounds through the app's own path: the store's URLSession and the real timer queue.
@Suite(.enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"), .timeLimit(.minutes(1)))
struct S3BoundsURLSessionTests {
    /// Worth: the real timer fires, and cancelling the real URLSession task makes URLSession stop the request (the
    /// connection closes, so a stalled root can't land minutes later): a boundary no fake proves.
    @Test func aStalledRootIsCutAndItsRequestStopped() throws {
        let bucket = "cut-" + UUID().uuidString.lowercased()
        var b = S3Store.Bounds()
        b.rootTotal = 0.4
        let s = S3Store(credentials: StaticS3Credentials(accessKeyID: "AKIAEXAMPLE", secret: Data("s".utf8), bucket: bucket,
                                                         endpoint: "https://s3.test", region: "r"),
                        scratch: FileManager.default.temporaryDirectory.appending(path: "vh-bounds-\(UUID().uuidString)"),
                        bounds: b, protocolClasses: [HangingProvider.self])
        let start = Date()
        #expect {
            try Data("root".utf8).withUnsafeBytes { try s.put(".vaulthalla/root", $0, condition: .none) }
        } throws: { e in
            guard case .outcomeUnknown(let why)? = e as? StoreError else { return false }
            return why.contains("total")
        }
        #expect(Date().timeIntervalSince(start) < 5)
        // URLSession tells the protocol to stop on a thread of its own, a moment after the cancellation: waited for,
        // within ten seconds.
        let deadline = Date().addingTimeInterval(10)
        while HangingProvider.stops(of: bucket) == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(HangingProvider.stops(of: bucket) == 1)
    }
}
