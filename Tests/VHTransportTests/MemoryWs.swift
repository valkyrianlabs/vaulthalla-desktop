import Foundation
import Synchronization
import Testing
import VHContract
@testable import VHTransport

/// The daemon's ws Router in memory, behind the client's links (``WsLink``): no socket, no WebSocket framing. Tests take
/// the frames it receives with `next()` and answer them (or not) explicitly, which keeps ordering deterministic; every
/// callback reaches the client on its own queue, as Network.framework's do. The real framing and TLS are
/// `WsClientTLSTests`' integration test.
final class MemoryWsServer: Sendable {
    private let state = Mutex(State())

    private struct State {
        var frames: [Received] = []
        var waiter: (id: UUID, continuation: CheckedContinuation<Received?, Never>)?
        var links: [ObjectIdentifier: MemoryWsLink] = [:]
        var opened = 0
    }

    /// A frame the server received, with the link it came on.
    struct Received: Sendable {
        let frame: JSONValue
        let link: MemoryWsLink

        var command: String { frame["command"]?.stringValue ?? "" }
        var requestId: String { frame["requestId"]?.stringValue ?? "" }

        /// Answers like the Router's `Response::SUCCESS`: `data` is left out when there is none.
        func ok(_ data: JSONValue? = nil, token: String? = nil) {
            var object: JSONObject = ["command": .string(command + ".response"), "status": "OK",
                                      "requestId": .string(requestId)]
            object["data"] = data
            object["token"] = token.map(JSONValue.string)
            link.deliver(.object(object))
        }

        /// An ERROR answer with `data` as given.
        func refuse(_ message: String, data: JSONValue) {
            link.deliver(["command": .string(command + ".response"), "status": "ERROR", "requestId": .string(requestId),
                          "error": .string(message), "data": data])
        }

        /// Answers like `respondWithCurrentError`: an ops refusal carries `data.code`.
        func refuse(_ message: String, code: String? = nil, status: String = "ERROR") {
            var object: JSONObject = ["command": .string(command + ".response"), "status": .string(status),
                                      "requestId": .string(requestId), "error": .string(message)]
            object["data"] = code.map { ["code": .string($0)] }
            link.deliver(.object(object))
        }
    }

    /// Each connection attempt's link: opens at once.
    var makeLink: @Sendable () -> any WsLink { { MemoryWsLink(server: self) } }

    /// Connections opened so far.
    var opened: Int { state.withLock { $0.opened } }

    func attach(_ link: MemoryWsLink) { state.withLock { $0.links[ObjectIdentifier(link)] = link; $0.opened += 1 } }
    func detach(_ link: MemoryWsLink) { _ = state.withLock { $0.links.removeValue(forKey: ObjectIdentifier(link)) } }

    func deliver(_ received: Received) {
        let waiter = state.withLock { state in
            defer { state.waiter = nil }
            if state.waiter == nil { state.frames.append(received) }
            return state.waiter
        }
        waiter?.continuation.resume(returning: received)
    }

    /// The next frame the client sends. Handed over the moment it is sent; the failsafe only keeps a client that never
    /// sends from hanging the test (it then gets nil).
    func next(failsafe: Duration = .seconds(5)) async -> Received? {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Received? in
                if !state.frames.isEmpty { return state.frames.removeFirst() }
                state.waiter = (id, continuation)
                return nil
            }
            if let ready { return continuation.resume(returning: ready) }
            Task {
                try? await Task.sleep(for: failsafe)
                let expired = state.withLock { state -> CheckedContinuation<Received?, Never>? in
                    guard let waiter = state.waiter, waiter.id == id else { return nil }
                    state.waiter = nil
                    return waiter.continuation
                }
                expired?.resume(returning: nil)
            }
        }
    }

    /// Frames received and not taken yet.
    var unread: Int { state.withLock { $0.frames.count } }

    /// Sends a frame on every open link (a server notice).
    func broadcast(_ value: JSONValue) {
        for link in state.withLock({ Array($0.links.values) }) { link.deliver(value) }
    }

    /// Drops every link, as a daemon restart would.
    func dropConnections() {
        for link in state.withLock({ s in defer { s.links.removeAll() }; return Array(s.links.values) }) { link.drop() }
    }
}

/// One client connection to a ``MemoryWsServer``.
final class MemoryWsLink: WsLink, @unchecked Sendable {
    private let server: MemoryWsServer
    private let lock = NSLock()
    private var queue: DispatchSerialQueue?
    private var events: (@Sendable (WsLinkEvent) -> Void)?
    private var frames: (@Sendable (Data) -> Void)?
    private var open = false

    init(server: MemoryWsServer) { self.server = server }

    func start(queue: DispatchSerialQueue, events: @escaping @Sendable (WsLinkEvent) -> Void,
               frames: @escaping @Sendable (Data) -> Void) {
        lock.withLock {
            self.queue = queue
            self.events = events
            self.frames = frames
            open = true
        }
        server.attach(self)
        queue.async { [self] in if isOpen { events(.ready) } }
    }

    private var isOpen: Bool { lock.withLock { open } }

    func send(_ frame: Data, failed: @escaping @Sendable () -> Void) {
        guard isOpen, let value = try? JSONDecoder().decode(JSONValue.self, from: frame) else {
            lock.withLock { queue }?.async(execute: failed)
            return
        }
        server.deliver(MemoryWsServer.Received(frame: value, link: self))
    }

    func cancel() {
        lock.withLock { open = false }
        server.detach(self)
    }

    /// A frame from the server, on the client's queue.
    func deliver(_ value: JSONValue) {
        let data = try! JSONEncoder().encode(value)
        let target = lock.withLock { () -> (DispatchSerialQueue, @Sendable (Data) -> Void)? in
            guard open, let queue, let frames else { return nil }
            return (queue, frames)
        }
        guard let target else { return }
        let (queue, frames) = target
        queue.async { [self] in if isOpen { frames(data) } }
    }

    /// The connection drops.
    func drop() {
        let target = lock.withLock { () -> (DispatchSerialQueue, @Sendable (WsLinkEvent) -> Void)? in
            guard open, let queue, let events else { return nil }
            open = false
            return (queue, events)
        }
        guard let target else { return }
        let (queue, events) = target
        queue.async { events(.lost("dropped by the server")) }
    }
}

/// A ``WsTimer`` the test moves by hand: a sleep returns once ``advance(by:)`` passes its deadline (or the task is
/// cancelled), so a 15-second timeout or a backoff takes no time.
final class TestWsTimer: WsTimer, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration = .zero
    private var sleepers: [UUID: (deadline: Duration, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var cancelled: Set<UUID> = []

    var now: Duration { lock.withLock { current } }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    if deadline <= current || cancelled.contains(id) { return true }
                    sleepers[id] = (deadline, continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let sleeper = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                cancelled.insert(id)
                return sleepers.removeValue(forKey: id)?.continuation
            }
            sleeper?.resume()
        }
        try Task.checkCancellation()
    }

    /// Moves time on; every sleep whose deadline has come returns.
    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            current += duration
            let ids = sleepers.filter { $0.value.deadline <= current }.map(\.key)
            return ids.compactMap { sleepers.removeValue(forKey: $0)?.continuation }
        }
        due.forEach { $0.resume() }
    }
}

/// `task`'s outcome. Settles as soon as the client settles it; the failsafe only keeps a request the client never
/// settles from hanging the test (it is then cancelled and the test fails).
func settled<T: Sendable>(_ task: Task<T, any Error>, failsafe: Duration = .seconds(5)) async -> Result<T, any Error> {
    let watchdog = Task {
        try await Task.sleep(for: failsafe)
        Issue.record("the request never settled")
        task.cancel()
    }
    let result = await task.result
    watchdog.cancel()
    return result
}

/// The first element of `stream` that satisfies `predicate`, handed over as it arrives; nil if none comes before the
/// failsafe (a stream that never yields one fails the test instead of hanging it).
func first<T: Sendable>(_ stream: AsyncStream<T>, failsafe: Duration = .seconds(5),
                        where predicate: @escaping @Sendable (T) -> Bool) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask {
            for await element in stream where predicate(element) { return element }
            return nil
        }
        group.addTask {
            try? await Task.sleep(for: failsafe)
            return nil
        }
        let result = await group.next() ?? nil
        group.cancelAll()
        return result
    }
}
