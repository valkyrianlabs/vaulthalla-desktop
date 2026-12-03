import Foundation
import Observation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHNodes
import VHTransport

// Time and hand-offs for VHNodes' tests: a clock that moves only when a test says, signal-driven waits (no polling of
// the wall clock), a serial executor that knows when everything in a test has run out of work, and a transport that
// holds chosen answers until released. The wall clock appears only as a failsafe: a wait that should be met at once
// fails after a few seconds instead of hanging.

// MARK: - Signals and waits

/// Tells whoever subscribed that something they watch may have changed.
final class Signal: Sendable {
    private let subscribers = Mutex<[UUID: @Sendable () -> Void]>([:])

    func fire() {
        let all = subscribers.withLock { Array($0.values) }
        for subscriber in all { subscriber() }
    }

    func subscribe(_ subscriber: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        subscribers.withLock { $0[id] = subscriber }
        return id
    }

    func unsubscribe(_ id: UUID) {
        subscribers.withLock { $0[id] = nil }
    }
}

/// One waiter's wake-ups: a version that moves on every poke, and whether the failsafe went off.
private final class Wake: Sendable {
    private struct State {
        var version = 0
        var expired = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    var version: Int { state.withLock { $0.version } }
    var expired: Bool { state.withLock { $0.expired } }

    func poke() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.version += 1
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func expire() {
        state.withLock { $0.expired = true }
        poke()
    }

    /// Returns once the version is no longer `seen`.
    func wait(after seen: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.version != seen { return true }
                state.waiter = continuation
                return false
            }
            if now { continuation.resume() }
        }
    }
}

/// Waits until `condition` holds, re-checking it whenever one of `signals` fires or an `@Observable` value it reads
/// changes. The failsafe (wall clock) only turns a wait that should end at once into a failure instead of a hang.
func waitUntil(_ what: String, signals: [Signal] = [], failsafe: Duration = .seconds(5),
           isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async throws {
    let wake = Wake()
    let ids = signals.map { signal in signal.subscribe { wake.poke() } }
    defer { for (signal, id) in zip(signals, ids) { signal.unsubscribe(id) } }
    let alarm = Task {
        try? await Task.sleep(for: failsafe)
        wake.expire()
    }
    defer { alarm.cancel() }
    while true {
        let seen = wake.version
        let met = withObservationTracking { condition() } onChange: { wake.poke() }
        if met { return }
        if wake.expired { throw TestFailure("\(what): not within the \(failsafe) failsafe") }
        await wake.wait(after: seen)
    }
}

// MARK: - A clock tests move

/// A clock that moves only when the test says (``advance(by:)``, ``advanceToNextDeadline()``). Sleepers whose deadline
/// has come resume in deadline order; a cancelled sleeper throws `CancellationError`. ``changes`` fires whenever a
/// sleeper starts, ends or is cancelled.
final class ManualClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Swift.Duration

        func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
        static func + (lhs: Instant, rhs: Swift.Duration) -> Instant { lhs.advanced(by: rhs) }
    }

    private struct Sleeper {
        var deadline: Instant
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var nextID: UInt64 = 0
        var sleepers: [UInt64: Sleeper] = [:]
    }

    private let state = Mutex(State())
    let changes = Signal()

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Swift.Duration { .zero }

    /// The clock for the module under test (time since now).
    var time: ClockTime { ClockTime(self) }

    /// Tasks asleep on the clock now.
    var sleepers: Int { state.withLock { $0.sleepers.count } }

    /// When each sleeper wakes, as time from now, soonest first.
    var pending: [Swift.Duration] {
        state.withLock { state in state.sleepers.values.map { state.now.duration(to: $0.deadline) }.sorted() }
    }

    func sleep(until deadline: Instant, tolerance: Swift.Duration? = nil) async throws {
        let id = state.withLock { state in
            defer { state.nextID += 1 }
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Outcome { case asleep, due, cancelled }
                let outcome = state.withLock { state -> Outcome in
                    if Task.isCancelled { return .cancelled }
                    if deadline <= state.now { return .due }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return .asleep
                }
                switch outcome {
                case .asleep: changes.fire()
                case .due: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            if let sleeper = state.withLock({ $0.sleepers.removeValue(forKey: id) }) {
                sleeper.continuation.resume(throwing: CancellationError())
                changes.fire()
            }
        }
    }

    /// Moves time on by `duration` and wakes every sleeper whose deadline has come.
    func advance(by duration: Swift.Duration) {
        advance(to: now + duration)
    }

    func advance(to instant: Instant) {
        let due = state.withLock { state -> [Sleeper] in
            if state.now < instant { state.now = instant }
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
                .sorted { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) }
            for (id, _) in due { state.sleepers[id] = nil }
            return due.map(\.value)
        }
        for sleeper in due { sleeper.continuation.resume() }
        if !due.isEmpty { changes.fire() }
    }

    /// Moves time to the soonest sleeper's deadline and wakes it (and any due with it). False when nobody sleeps.
    @discardableResult
    func advanceToNextDeadline() -> Bool {
        guard let next = state.withLock({ $0.sleepers.values.map(\.deadline).min() }) else { return false }
        advance(to: next)
        return true
    }

    /// Until at least `count` tasks sleep on the clock.
    func waitForSleepers(_ count: Int = 1, _ what: String = "sleepers") async throws {
        try await waitUntil("\(count) \(what) on the clock", signals: [changes]) { sleepers >= count }
    }

    /// Until the sleepers' wake-ups (time from now, soonest first) are exactly `expected`.
    func waitFor(pending expected: [Swift.Duration]) async throws {
        try await waitUntil("sleepers due in \(expected)", signals: [changes]) { pending == expected }
    }

    /// Once `count` tasks sleep on the clock, moves it on by `duration`.
    func tick(_ duration: Swift.Duration, whenSleeping count: Int = 1) async throws {
        try await waitForSleepers(count)
        advance(by: duration)
    }
}

// MARK: - Running out of work

/// A serial executor for a test's tasks that knows when all of them are waiting: then only the clock can move them on.
/// Tasks started with ``Simulation/run(_:)`` and their child tasks run here; an unstructured `Task {}` inside them
/// would not, so the code it drives must use structured concurrency (or be driven otherwise).
final class SimulatedExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "sh.vaulthalla.test.simulated-executor")
    private let pendingJobs = Mutex(0)
    let idle = Signal()

    var pending: Int { pendingJobs.withLock { $0 } }

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        pendingJobs.withLock { $0 += 1 }
        queue.async { [self] in
            unowned.runSynchronously(on: asUnownedTaskExecutor())
            let left = pendingJobs.withLock { count -> Int in
                count -= 1
                return count
            }
            if left == 0 { idle.fire() }
        }
    }
}

/// Runs code in virtual time: whenever every task it started is waiting, the clock jumps to the next deadline. So a
/// schedule of probes, staggers and timeouts plays out exactly, in microseconds, the same way every run.
struct Simulation {
    let clock = ManualClock()
    let executor = SimulatedExecutor()

    private final class Box<T: Sendable>: Sendable {
        let value = Mutex<T?>(nil)
    }

    /// Runs `body` to completion. With `cancelAt`, time stops there: the task is cancelled once nothing before it is
    /// left, and runs on (without time moving) until it returns.
    func run<T: Sendable>(cancelAt: Swift.Duration? = nil,
                          _ body: @escaping @Sendable () async -> T) async throws -> T {
        let box = Box<T>()
        let task = Task(executorPreference: executor) {
            let result = await body()
            box.value.withLock { $0 = result }
        }
        var cancelled = false
        for _ in 0..<10_000 {
            try await waitUntil("the simulated tasks to settle", signals: [executor.idle]) { executor.pending == 0 }
            if let result = box.value.withLock({ $0 }) { return result }
            if let cancelAt, !cancelled {
                let limit = ManualClock.Instant(offset: cancelAt)
                if let next = clock.pending.first, clock.now + next <= limit {
                    clock.advanceToNextDeadline()
                } else {
                    clock.advance(to: limit)
                    task.cancel()
                    cancelled = true
                }
                continue
            }
            guard clock.advanceToNextDeadline() else {
                throw TestFailure("the simulated tasks wait on something other than the clock")
            }
        }
        task.cancel()
        throw TestFailure("the simulated tasks never finished (10 000 deadlines)")
    }
}

// MARK: - Holding answers

/// A ``ScriptedNode`` whose answers to chosen commands are held until the test releases them: the answer is made when
/// the request arrives (so it shows the node as it was then) and returned on release. ``changes`` fires on every
/// arrival and every answer returned.
final class HeldNode: NodeTransport {
    let base: ScriptedNode
    let changes = Signal()

    private struct State {
        var held: Set<String> = []
        var parked: [(command: String, continuation: CheckedContinuation<Void, Never>)] = []
        var answered: [String: Int] = [:]
    }

    private let state = Mutex(State())

    init(_ base: ScriptedNode) { self.base = base }

    /// Holds the answers to `command` from now on.
    func hold(_ command: String) { state.withLock { _ = $0.held.insert(command) } }

    /// Stops holding `command` and returns the answers held so far.
    func release(_ command: String) {
        let parked = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.held.remove(command)
            let mine = state.parked.filter { $0.command == command }.map(\.continuation)
            state.parked.removeAll { $0.command == command }
            return mine
        }
        for continuation in parked { continuation.resume() }
    }

    func releaseAll() {
        let parked = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.held = []
            defer { state.parked = [] }
            return state.parked.map(\.continuation)
        }
        for continuation in parked { continuation.resume() }
    }

    /// Requests that arrived for `command`, answered or held.
    func count(of command: String) -> Int { base.count(of: command) }

    /// Answers returned for `command`.
    func answered(_ command: String) -> Int { state.withLock { $0.answered[command] ?? 0 } }

    func held(_ command: String) -> Int { state.withLock { $0.parked.filter { $0.command == command }.count } }

    func commandSupport(_ command: WsCommand) async -> ProtocolSupport { await base.commandSupport(command) }

    func capabilitySupport(_ capability: WsCapability) async -> ProtocolSupport {
        await base.capabilitySupport(capability)
    }

    func send<R: WsRequest>(_ request: R.Type, payload: R.Payload) async throws(WsError) -> R.Response {
        let result: Result<R.Response, WsError>
        do throws(WsError) {
            result = .success(try await base.send(request, payload: payload))
        } catch {
            result = .failure(error)
        }
        await deliver(R.command.rawValue)
        return try result.get()
    }

    func sendSensitive(_ command: WsCommand, payload: SecretBytes) async throws(WsError) -> SecretBytes {
        let result: Result<SecretBytes, WsError>
        do throws(WsError) {
            result = .success(try await base.sendSensitive(command, payload: payload))
        } catch {
            result = .failure(error)
        }
        await deliver(command.rawValue)
        return try result.get()
    }

    private func deliver(_ command: String) async {
        changes.fire()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                guard state.held.contains(command) else { return true }
                state.parked.append((command, continuation))
                return false
            }
            if now { continuation.resume() }
        }
        state.withLock { $0.answered[command, default: 0] += 1 }
        changes.fire()
    }
}
