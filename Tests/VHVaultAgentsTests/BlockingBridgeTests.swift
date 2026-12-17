import Foundation
import Testing
@testable import VHVaultAgents

/// A door async work waits at until the test opens it.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen {
                lock.unlock()
                c.resume()
            } else {
                waiting.append(c)
                lock.unlock()
            }
        }
    }

    func open() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        for c in resumed { c.resume() }
    }
}

/// What happened, in order, as the bodies say it.
final class Events: Sendable {
    let stream: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func say(_ event: String) { continuation.yield(event) }

    /// The next `n` events.
    func next(_ n: Int) async -> [String] {
        var out: [String] = []
        for await e in stream {
            out.append(e)
            if out.count == n { break }
        }
        return out
    }
}

/// Worth: catches the bridge between vl-mcp's synchronous callbacks and the engine's async work deadlocking, running a
/// body on the cooperative pool or the main thread, growing threads without bound, letting one AI app hold every
/// thread, keeping a cancelled caller waiting, or keeping a thread forever on work that never answers. No real waits but
/// the one limit test's millisecond.
@Suite struct BlockingBridgeTests {
    @Test func aBodyRunsOnTheBridgesOwnThreadAndWaitsForAsyncWork() async throws {
        let bridge = BlockingBridge()
        let answer = await bridge.run(key: "codex") { run -> String in
            let thread = Thread.current
            let value = run.wait { () async -> Int in
                await Task.yield()
                return 42
            }
            return "\(thread.name ?? "") \(Thread.isMainThread) \(value ?? 0) \(run.stopped == nil)"
        }
        #expect(answer?.hasPrefix("vaulthalla ai tools ") == true)
        #expect(answer?.hasSuffix(" false 42 true") == true)
    }

    @Test func aCancelledCallerIsAnsweredAtOnceAndItsBodyStops() async throws {
        let bridge = BlockingBridge(limits: .init(threads: 1, perKey: 1))
        let gate = Gate(), events = Events()
        let outcomes = Locked<[String]>([])
        // The only thread is held by a body waiting at the gate.
        let held = Task {
            await bridge.run(key: "a") { run -> Int in
                events.say("held started")
                let value = run.wait { await gate.wait(); return 1 }
                outcomes.withLock { $0.append("held: \(value.map(String.init) ?? "nil") \(String(describing: run.stopped))") }
                events.say("held ended")
                return value ?? -1
            }
        }
        #expect(await events.next(1) == ["held started"])
        // Queued behind it: cancelled, it never runs.
        let queued = Task { await bridge.run(key: "b") { _ in outcomes.withLock { $0.append("queued ran") } } }
        queued.cancel()
        #expect(await queued.value == nil)
        // Running: its caller is answered at once, and its wait ends.
        held.cancel()
        #expect(await held.value == nil)
        #expect(await events.next(1) == ["held ended"])
        #expect(outcomes.withLock { $0 } == ["held: nil Optional(VHVaultAgents.BlockingRun.Stop.cancelled)"])
        // The late answer goes nowhere; the thread is free again.
        gate.open()
        #expect(await bridge.run(key: "b") { _ in 7 } == 7)
        #expect(bridge.counts.threads == 1)
    }

    @Test func aCallerCancelledBeforeItAsksGetsNilAndNothingRuns() async throws {
        let bridge = BlockingBridge()
        let ran = Locked(false)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await bridge.run(key: "a") { _ in ran.withLock { $0 = true } }
        }
        #expect(await task.value == nil)
        #expect(!ran.withLock { $0 })
    }

    @Test func workThatNeverAnswersEndsItsWaitAndEveryLaterOne() async throws {
        let bridge = BlockingBridge(limits: .init(threads: 1, perKey: 1, wait: .milliseconds(1)))
        let gate = Gate()
        let answer = await bridge.run(key: "a") { run -> String in
            let first = run.wait { await gate.wait(); return 1 }
            let second = run.wait { 2 }
            return "\(String(describing: first)) \(String(describing: second)) \(String(describing: run.stopped))"
        }
        #expect(answer == "nil nil Optional(VHVaultAgents.BlockingRun.Stop.timedOut)")
        gate.open()
        // The thread went back to work.
        #expect(await bridge.run(key: "a") { _ in 3 } == 3)
    }

    @Test func threadsAndEachAppAreBounded() async throws {
        let bridge = BlockingBridge(limits: .init(threads: 2, perKey: 1))
        let gates = ["a1": Gate(), "a2": Gate(), "b1": Gate()]
        let events = Events()
        let tasks = gates.keys.sorted().map { name in
            Task {
                await bridge.run(key: String(name.prefix(1))) { run -> String in
                    events.say(name)
                    _ = run.wait { await gates[name]!.wait() }
                    return name
                }
            }
        }
        // One of app a's and app b's run; a's other waits for a's first, though a thread could be made for it.
        let first = await events.next(2)
        #expect(first.contains("b1"))
        #expect(first.filter { $0.hasPrefix("a") }.count == 1)
        #expect(bridge.counts.running == 2)
        #expect(bridge.counts.threads == 2)
        let firstA = first.first { $0.hasPrefix("a") }!
        gates[firstA]!.open()
        let secondA = firstA == "a1" ? "a2" : "a1"
        #expect(await events.next(1) == [secondA])
        for gate in gates.values { gate.open() }
        var done: [String] = []
        for task in tasks { if let name = await task.value { done.append(name) } }
        #expect(done.sorted() == ["a1", "a2", "b1"])
        #expect(bridge.counts.threads <= 2)
    }

    @Test func manyCallersAtOnceAllGetTheirOwnAnswer() async throws {
        let bridge = BlockingBridge(limits: .init(threads: 3, perKey: 2))
        let answers = await withTaskGroup(of: Int?.self) { group in
            for i in 0 ..< 64 {
                group.addTask { await bridge.run(key: "app\(i % 4)") { run in run.wait { await Task.yield(); return i } ?? -1 } }
            }
            var out: [Int] = []
            for await a in group { if let a { out.append(a) } }
            return out
        }
        #expect(answers.sorted() == Array(0 ..< 64))
        #expect(bridge.counts.threads <= 3)
    }
}
