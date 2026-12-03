import Foundation
import Observation
import Synchronization

/// Fires once; whoever waits resumes then, or at once if it already fired. Tests wait on what a fake or the code under
/// test signals instead of sleeping and polling.
///
/// ``wait(upTo:)`` gives up after a few seconds of real time, so a signal that never comes fails the test instead of
/// hanging it. That bound is a safety net only: a passing test never reaches it, and no test measures it.
final class Beacon: Sendable {
    private struct State {
        var fired = false
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    private let state = Mutex(State())

    init() {}

    var hasFired: Bool { state.withLock { $0.fired } }

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    /// True once fired; false after `bound`, or when the waiting task is cancelled.
    func wait(upTo bound: Duration = .seconds(5)) async -> Bool {
        if hasFired { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.waitUntilFiredOrCancelled() }
            group.addTask {
                try? await Task.sleep(for: bound)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func waitUntilFiredOrCancelled() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let now: Bool? = state.withLock { state in
                    if state.fired { return true }
                    if Task.isCancelled { return false }
                    state.waiters[id] = continuation
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: false)
        }
    }
}

/// Runs `operation`, giving up (nil) after `bound` of real time: a safety net for a stream or a wait that should end
/// on its own, never what a test measures. `operation` must end when cancelled (stream iteration does).
func withSafetyBound<T: Sendable>(_ bound: Duration = .seconds(5),
                                  _ operation: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(for: bound)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// A clock that moves only when the test says (``advance(by:)``). A sleeper whose deadline has passed resumes at once,
/// including one that starts sleeping after the clock moved past it; a cancelled sleeper throws `CancellationError`
/// and is gone from ``sleepers`` before `cancel()` returns. ``whenSleepers(_:)`` signals when exactly that many
/// sleepers wait, so a test advances only once the code under test is asleep.
final class SteppedClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UUID: (deadline: Instant, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var watchers: [(count: Int, beacon: Beacon)] = []

        /// The beacons of watchers whose count is met now.
        mutating func met() -> [Beacon] {
            let count = sleepers.count
            let ready = watchers.filter { $0.count == count }
            watchers.removeAll { $0.count == count }
            return ready.map(\.beacon)
        }
    }

    private let state = Mutex(State())

    init() {}

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }
    var sleepers: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Instant, tolerance _: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Outcome { case wait, due, cancelled }
                let (outcome, met): (Outcome, [Beacon]) = state.withLock { state in
                    if Task.isCancelled { return (.cancelled, []) }
                    if deadline <= state.now { return (.due, []) }
                    state.sleepers[id] = (deadline, continuation)
                    return (.wait, state.met())
                }
                for beacon in met { beacon.fire() }
                switch outcome {
                case .wait: break
                case .due: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let (sleeper, met) = state.withLock { state in
                let sleeper = state.sleepers.removeValue(forKey: id)
                return (sleeper, sleeper == nil ? [] : state.met())
            }
            for beacon in met { beacon.fire() }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves the clock forward and resumes every sleeper now due.
    func advance(by duration: Duration) {
        let (due, met) = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers.removeValue(forKey: id) }
            return (due.values.map(\.continuation), due.isEmpty ? [] : state.met())
        }
        for beacon in met { beacon.fire() }
        for continuation in due { continuation.resume() }
    }

    /// Fires when exactly `count` sleepers wait (at once if they do now).
    func whenSleepers(_ count: Int) -> Beacon {
        let beacon = Beacon()
        let now = state.withLock { state in
            if state.sleepers.count == count { return true }
            state.watchers.append((count, beacon))
            return false
        }
        if now { beacon.fire() }
        return beacon
    }
}

/// Waits until `condition`, which reads observable (`@Observable`) state on the main actor, holds: it is re-checked
/// each time something it read changes, never on a timer. False if it still doesn't hold after `bound` of real time
/// (a safety net, as in ``Beacon``).
@MainActor
func until(upTo bound: Duration = .seconds(5), _ condition: @escaping @MainActor () -> Bool) async -> Bool {
    // Each round waits for one change; a condition settles within a handful of them.
    for _ in 0..<1000 {
        let changed = Beacon()
        // Evaluated and tracked in one main-actor step: nothing can change in between.
        let holds = withObservationTracking { condition() } onChange: { changed.fire() }
        if holds { return true }
        guard await changed.wait(upTo: bound) else { return condition() }
    }
    return condition()
}
