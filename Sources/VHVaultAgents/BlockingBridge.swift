import Foundation
import Synchronization

/// Runs synchronous work that waits on async work: vl-mcp's flow calls the host's callbacks synchronously, and this
/// Mac's engine answers asynchronously. Each body runs on one of a few threads of this bridge's own (never the main
/// thread or the cooperative pool), and blocks there while ``BlockingRun/wait(_:)`` waits for an async operation, which
/// runs on the cooperative pool as any task does.
///
/// - **Bounded.** At most `threads` bodies run at once, and at most `perKey` of one key (one AI app), so one app can't
///   hold every thread. More wait in order of arrival without holding a thread; one whose key is at its limit lets the
///   next key's go first. Threads are made as needed, up to `threads`, and kept.
/// - **Cancelled callers** get nil at once: a queued body never runs; a running one sees its waits end (nil) and
///   finishes on its own thread, its result dropped.
/// - **An async operation that never answers** ends its wait after `wait` (nil), and the run counts as stopped: every
///   later wait of it ends at once. The operation itself is left to finish; it holds nothing of the body's.
final class BlockingBridge: Sendable {
    struct Limits: Sendable {
        var threads = 4
        var perKey = 2
        /// The longest one ``BlockingRun/wait(_:)`` waits.
        var wait: Duration = .seconds(120)
    }

    let limits: Limits
    private let pool: Pool

    init(limits: Limits = Limits()) {
        precondition(limits.threads > 0 && limits.perKey > 0)
        self.limits = limits
        pool = Pool(limits: limits)
    }

    /// The threads end once nothing is left to run.
    deinit { pool.close() }

    /// Bodies running now, and threads made.
    var counts: (running: Int, threads: Int) { pool.counts }

    /// `body`'s value, run on one of the bridge's threads with a ``BlockingRun`` of its own; nil when the calling task was
    /// cancelled first.
    func run<T: Sendable>(key: String, _ body: @escaping @Sendable (BlockingRun) -> T) async -> T? {
        let delivery = Delivery<T>()
        let job = Job(key: key, run: BlockingRun(limit: limits.wait), delivery: delivery) { run in delivery.deliver(body(run)) }
        let pool = pool
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
                delivery.attach(done)
                pool.enqueue(job)
            }
        } onCancel: {
            pool.cancel(job)
        }
    }

    /// One body to run.
    final class Job: @unchecked Sendable {
        let key: String
        let run: BlockingRun
        let delivery: any Abandonable
        let work: @Sendable (BlockingRun) -> Void
        /// Guarded by the pool's condition.
        var phase = Phase.waiting

        enum Phase { case waiting, queued, running, finished, cancelled }

        init(key: String, run: BlockingRun, delivery: any Abandonable, work: @escaping @Sendable (BlockingRun) -> Void) {
            self.key = key
            self.run = run
            self.delivery = delivery
            self.work = work
        }
    }

    /// The queue and the threads, behind one condition (idle threads wait on it for work).
    final class Pool: @unchecked Sendable {
        let limits: Limits
        private let condition = NSCondition()
        private var queue: [Job] = []
        private var running: [String: Int] = [:]
        private var threads = 0
        private var idle = 0
        private var closed = false

        init(limits: Limits) { self.limits = limits }

        /// Bodies running now, and threads made (for tests).
        var counts: (running: Int, threads: Int) {
            condition.withLock { (running.values.reduce(0, +), threads) }
        }

        func close() {
            condition.withLock {
                closed = true
                condition.broadcast()
            }
        }

        func enqueue(_ job: Job) {
            condition.lock()
            defer { condition.unlock() }
            guard job.phase == .waiting else { return }  // cancelled before it got here: already answered nil
            job.phase = .queued
            queue.append(job)
            if idle == 0, threads < limits.threads {
                threads += 1
                let thread = Thread { [self] in work() }
                thread.name = "vaulthalla ai tools \(threads)"
                thread.qualityOfService = .userInitiated
                thread.stackSize = 1 << 20
                thread.start()
            }
            condition.broadcast()
        }

        func cancel(_ job: Job) {
            condition.lock()
            let phase = job.phase
            switch phase {
            case .waiting:
                job.phase = .cancelled
            case .queued:
                job.phase = .cancelled
                queue.removeAll { $0 === job }
            case .running, .finished, .cancelled:
                break
            }
            condition.unlock()
            switch phase {
            case .waiting, .queued: job.delivery.abandon()
            case .running:
                // The caller first: a body woken by the stop could otherwise deliver its value before the nil.
                job.delivery.abandon()
                job.run.stop(.cancelled)
            case .finished, .cancelled: break
            }
        }

        /// One thread's loop: the first queued body whose key is under its limit, run, and again; it ends once the
        /// bridge is gone and nothing is queued.
        private func work() {
            condition.lock()
            while true {
                guard let index = queue.firstIndex(where: { running[$0.key, default: 0] < limits.perKey }) else {
                    if closed, queue.isEmpty { break }
                    idle += 1
                    condition.wait()
                    idle -= 1
                    continue
                }
                let job = queue.remove(at: index)
                job.phase = .running
                running[job.key, default: 0] += 1
                condition.unlock()
                job.run.thread = Thread.current
                job.work(job.run)
                condition.lock()
                job.phase = .finished
                running[job.key, default: 1] -= 1
                if running[job.key] == 0 { running[job.key] = nil }
                condition.broadcast()
            }
            threads -= 1
            condition.unlock()
        }
    }
}

/// One body's run, as the body sees it: its waits, and whether it was stopped.
final class BlockingRun: @unchecked Sendable {
    enum Stop: Sendable, Equatable {
        /// The caller is gone.
        case cancelled
        /// An async operation didn't answer in time.
        case timedOut
    }

    let limit: Duration
    private let condition = NSCondition()
    /// Guarded by `condition`.
    private var reason: Stop?
    /// The bridge's thread the body runs on (set before it starts); waits are made only there.
    fileprivate(set) var thread: Thread?

    init(limit: Duration) { self.limit = limit }

    /// Why the run was stopped; nil while it goes on.
    var stopped: Stop? { condition.withLock { reason } }

    func stop(_ why: Stop) {
        condition.withLock {
            if reason == nil { reason = why }
            condition.broadcast()
        }
    }

    /// `operation`'s value, the calling thread blocked until it comes; nil when the run is stopped first (or already),
    /// or the limit passes (the run is stopped then). Call it only from the body.
    func wait<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> T? {
        assert(thread == nil || thread === Thread.current, "a BlockingRun waits only on its own thread")
        let slot = Slot<T>()
        condition.lock()
        defer { condition.unlock() }
        if reason != nil { return nil }
        Task.detached { [self] in
            let value = await operation()
            condition.withLock {
                slot.value = value
                condition.broadcast()
            }
        }
        let deadline = Date.now.addingTimeInterval(limit / .seconds(1))
        while true {
            if let value = slot.value { return value }
            if reason != nil { return nil }
            if !condition.wait(until: deadline), slot.value == nil {
                if reason == nil { reason = .timedOut }
                return nil
            }
        }
    }

    /// An async operation's value once it comes (guarded by the run's condition).
    private final class Slot<T>: @unchecked Sendable {
        var value: T?
    }
}

/// What a cancelled caller is answered with.
protocol Abandonable: Sendable {
    func abandon()
}

/// The caller's continuation, resumed exactly once: with the body's value, or nil when abandoned first.
final class Delivery<T: Sendable>: Abandonable, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var answer: T??

    func attach(_ continuation: CheckedContinuation<T?, Never>) {
        lock.lock()
        if let answer {
            lock.unlock()
            continuation.resume(returning: answer)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func deliver(_ value: T) { settle(value) }
    func abandon() { settle(nil) }

    private func settle(_ value: T?) {
        lock.lock()
        guard answer == nil else { return lock.unlock() }
        answer = .some(value)
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: value)
    }
}
