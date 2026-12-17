import Foundation
import Testing
import VHAgentWire
import VHCore
import VHVaultKeys
@testable import VHVaultAccess
@testable import VHVaultAgents
@testable import VHVaultEngine

/// An engine that holds the requests `holds` picks at a gate until the test opens it, saying each one it holds.
final class GateEngine: VaultEngineAccess, @unchecked Sendable {
    let inner: any VaultEngineAccess
    let holds: @Sendable (EngineRequest) -> Bool
    let gate = Gate()
    let events = Events()

    init(inner: any VaultEngineAccess, holds: @escaping @Sendable (EngineRequest) -> Bool) {
        self.inner = inner
        self.holds = holds
    }

    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        if holds(request) {
            events.say("held")
            await gate.wait()
        }
        return try await inner.perform(request)
    }
}

/// An engine that refuses everything.
struct RefusingEngine: VaultEngineAccess {
    let failure: EngineOpFailure
    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer { throw failure }
}

/// Worth: catches a file tool call on this Mac's vaults that goes on after its caller is gone or the app is locked,
/// keeps a thread forever on an engine that never answers, or answers one AI app's calls with another's while several
/// run at once; and a host that touches a call's memory after the call ended (run these under the thread sanitizer).
@Suite struct ThisMacToolsRunTests {
    func setUp(limits: BlockingBridge.Limits = .init()) throws -> (ThisMacTools, TestSource, TestVault, Locked<Bool>) {
        let grants = AIAppGrants(store: AccessStore(items: MemoryAccountItemStore()))
        let source = TestSource()
        let v = try TestVault(name: "Notes")
        try v.add(["docs/a.txt": "alpha", "docs/b.txt": "bravo"])
        source.add(v)
        for app in [AgentClient.codex, .claudeCode] { try grants.setRole(.basic("manager"), for: app, on: v.uid) }
        let paused = Locked(false)
        let tools = ThisMacTools(grants: grants, source: source, limits: limits, isPaused: { paused.withLock { $0 } })
        return (tools, source, v, paused)
    }

    @Test func aCallWhoseCallerIsGoneStopsAndItsLateAnswerTouchesNothing() async throws {
        let (tools, source, v, _) = try setUp(limits: .init(threads: 1, perKey: 1))
        let held = GateEngine(inner: v.access) { if case .read = $0 { true } else { false } }
        source.lock.withLock { source.engines[v.uid] = held }
        let call = Task { await tools.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt"], client: .codex) }
        #expect(await held.events.next(1) == ["held"])
        call.cancel()
        let abandoned = await call.value
        #expect(abandoned.outcome == nil)
        #expect(abandoned.result["isError"] == true)
        // The engine answers after the call is over: its answer goes nowhere, and the only thread works again.
        held.gate.open()
        source.lock.withLock { source.engines[v.uid] = v.access }
        let next = await tools.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt"], client: .codex)
        #expect(next.outcome?.refusal == "done")
    }

    @Test func lockingTheAppStopsACallAtItsNextQuestion() async throws {
        let (tools, source, v, paused) = try setUp()
        // Held while the vault's tree is read, before anything is decided or written.
        let held = GateEngine(inner: v.access) { if case .position = $0 { true } else { false } }
        source.lock.withLock { source.engines[v.uid] = held }
        let call = Task {
            await tools.handle(AgentRequest(client: .codex, method: .call, name: "fs_write",
                                            arguments: ["vault": "Notes", "path": "/docs/new.txt", "data": "x"]))
        }
        #expect(await held.events.next(1) == ["held"])
        paused.withLock { $0 = true }
        held.gate.open()
        #expect(await call.value.reason == .paused)
        #expect(try !v.vault.list(try v.entry(at: "/docs").uid).contains { $0.name == "new.txt" })
        #expect(v.changes.withLock { $0 } == 0)
    }

    @Test func anEngineThatNeverAnswersFailsTheCallAndFreesItsThread() async throws {
        let (tools, source, v, _) = try setUp(limits: .init(threads: 1, perKey: 1, wait: .milliseconds(5)))
        let held = GateEngine(inner: v.access) { _ in true }
        source.lock.withLock { source.engines[v.uid] = held }
        let failed = await tools.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt"], client: .codex)
        #expect(failed.outcome?.refusal == "failed")
        // Its one thread is free again, though the engine still hasn't answered.
        #expect(await tools.bridge.run(key: AgentClient.codex.rawValue) { _ in 1 } == 1)
        held.gate.open()
    }

    @Test func onlyTheVaultTheCallNamesIsOpened() async throws {
        let (tools, source, v, _) = try setUp()
        let other = try TestVault(name: "Other")
        source.add(other)
        try tools.grants.setRole(.basic("manager"), for: .codex, on: other.uid)
        _ = await tools.call("vaults_accessible_list", [:], client: .codex)
        let none = await tools.call("fs_list", ["vault": "Nope", "path": "/"], client: .codex)
        #expect(none.outcome?.refusal == "vault_not_found")
        #expect(source.lock.withLock { source.asked }.isEmpty)
        let read = await tools.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt"], client: .codex)
        #expect(read.outcome?.refusal == "done")
        #expect(source.lock.withLock { source.asked } == [v.uid])
    }

    @Test func aVaultThatCantBeReadNowSaysSo() async throws {
        let (tools, source, v, _) = try setUp()
        for (failure, refusal) in [(EngineOpFailure.engine(status: VaultStatus.busy, name: "busy"), "busy"),
                                   (.unavailable("not now"), "unavailable")] {
            source.lock.withLock { source.engines[v.uid] = RefusingEngine(failure: failure) }
            let called = await tools.call("fs_list", ["vault": "Notes", "path": "/"], client: .codex)
            #expect(called.outcome?.refusal == refusal)
            #expect(called.outcome?.at == "path")
        }
    }

    @Test func severalAppsAndSeveralCallsOfOneAppAtOnce() async throws {
        let (tools, _, v, _) = try setUp(limits: .init(threads: 3, perKey: 2))
        let verdicts = await withTaskGroup(of: String.self) { group in
            for i in 0 ..< 24 {
                let app: AgentClient = i.isMultiple(of: 2) ? .codex : .claudeCode
                group.addTask {
                    let called = i % 3 == 0
                        ? await tools.call("fs_write", ["vault": "Notes", "path": .string("/docs/n\(i).txt"), "data": "x"], client: app)
                        : await tools.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt"], client: app)
                    return called.outcome?.refusal ?? "none"
                }
            }
            var out: [String] = []
            for await verdict in group { out.append(verdict) }
            return out
        }
        #expect(verdicts == Array(repeating: "done", count: 24))
        #expect(try v.vault.list(try v.entry(at: "/docs").uid).count == 2 + 8)
        #expect(tools.bridge.counts.threads <= 3)
    }
}
