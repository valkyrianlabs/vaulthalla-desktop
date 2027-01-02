import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// `NodeQueries`: caching, deduplicated fetches, invalidation after mutations, polling that pauses with the app, typed
/// denials, stale values through a disconnect, and the needs-confirmation round trip. The cache, deduplication, polling
/// and confirmation logic are the app's own, so an in-memory node (``ScriptedNode``) answers, staleness and polling run
/// on a ``SteppedClock``, and every wait is on a signal (a request the node received, an observed value changing).
@MainActor @Suite(.timeLimit(.minutes(1))) struct NodeQueriesTests {
    private func withStore(_ configure: (inout NodeQueries.Configuration) -> Void = { _ in },
                           _ body: @MainActor (NodeQueries, ScriptedNode, SteppedClock) async throws -> Void)
        async throws
    {
        let node = ScriptedNode()
        let clock = SteppedClock()
        var configuration = NodeQueries.Configuration()
        configure(&configuration)
        try await body(NodeQueries(transport: node, configuration: configuration, clock: clock), node, clock)
    }

    /// Worth: an older node or a copy denial leaves Duplicate unavailable, even after a previous allowed check.
    @Test func duplicateAvailabilityUsesTheExactReadOnlyCheck() async throws {
        try await withStore { store, node, _ in
            let command = "fs.entry.duplicate.check"
            let from = VaultPath(normalizing: "/clip.mov")
            let to = VaultPath(normalizing: "/clip copy.mov")
            node.answer(command) { payload in
                #expect(payload["from"]?.stringValue == from.rawValue)
                #expect(payload["to"]?.stringValue == to.rawValue)
                return .ok(["from": .string(from.rawValue), "to": .string(to.rawValue)])
            }
            #expect(await store.duplicateRefusal(vaultID: 1, from: from, to: to) == nil)
            node.answer(command) { _ in .refuse("Copy is denied for this path.", code: "denied") }
            #expect(await store.duplicateRefusal(vaultID: 1, from: from, to: to) == "Copy is denied for this path.")
            node.answer(command) { _ in .refuse("Unknown command", code: "unknown_command") }
            #expect(await store.duplicateRefusal(vaultID: 1, from: from, to: to)?.contains("Update Vaulthalla") == true)
            #expect(node.count(of: "fs.entry.copy") == 0)
        }
    }

    /// Worth: views asking for the same key share one value, asking alone doesn't fetch, a fresh value isn't refetched
    /// and an invalidated one is.
    @Test func cachesByKeyAndServesFreshValues() async throws {
        try await withStore { store, node, _ in
            node.answer("storage.vault.list") { _ in .ok(["vaults": [Samples.vault(id: 1, name: "Photos")]]) }
            let list = store.query(Ws.Storage.Vault.List.self)
            #expect(store.query(Ws.Storage.Vault.List.self) === list)
            #expect(store.query(Ws.Storage.Vault.Get.self, .init(id: 1))
                !== store.query(Ws.Storage.Vault.Get.self, .init(id: 2)))
            if case .idle = list.state {} else { Issue.record("asking must not fetch") }

            await list.refreshIfStale()
            #expect(list.value?.vaults.map(\.name) == ["Photos"])
            #expect(list.updatedAt != nil)
            #expect(store.hasAnswered)
            // Fresh: a second view appearing doesn't ask again.
            await list.refreshIfStale()
            #expect(node.count(of: "storage.vault.list") == 1)
            // Invalidated: it does.
            list.invalidate()
            await list.refreshIfStale()
            #expect(node.count(of: "storage.vault.list") == 2)
        }
    }

    /// Worth: a value older than `staleAfter` is fetched again when a view appears, and not before.
    @Test func staleValuesAreRefetched() async throws {
        try await withStore({ $0.staleAfter = .milliseconds(50) }) { store, node, clock in
            node.answer("stats.dashboard.severity") { _ in .ok(Samples.severity("healthy")) }
            let severity = store.query(Ws.Stats.Dashboard.Severity.self)
            await severity.refreshIfStale()
            clock.advance(by: .milliseconds(49))
            #expect(!severity.isStale)
            await severity.refreshIfStale()
            #expect(node.count(of: "stats.dashboard.severity") == 1)
            clock.advance(by: .milliseconds(31))
            #expect(severity.isStale)
            await severity.refreshIfStale()
            #expect(node.count(of: "stats.dashboard.severity") == 2)
        }
    }

    /// Worth: refreshes asked for while a fetch is under way (three views appearing at once) join it: one request.
    @Test func deduplicatesConcurrentFetches() async throws {
        try await withStore { store, node, _ in
            let release = Beacon()
            node.answer("stats.dashboard.severity", gate: release) { _ in .ok(Samples.severity("warning")) }
            let severity = store.query(Ws.Stats.Dashboard.Severity.self)
            let first = Task { await severity.refresh() }
            #expect(await node.received("stats.dashboard.severity", count: 1).wait(), "the first fetch is under way")
            // Each joiner signals right before asking; asking reaches the in-flight check without suspending.
            let asked = (Beacon(), Beacon())
            let second = Task { asked.0.fire(); await severity.refresh() }
            let viaKey = Task { asked.1.fire(); await store.query(Ws.Stats.Dashboard.Severity.self).refresh() }
            #expect(await asked.0.wait())
            #expect(await asked.1.wait())
            release.fire()
            _ = await (first.value, second.value, viaKey.value)
            #expect(node.count(of: "stats.dashboard.severity") == 1)
            #expect(severity.value?.stats.overallStatus == "warning")
        }
    }

    /// Worth: stale-while-revalidate: the last value stays on screen while a refresh is under way.
    @Test func keepsTheLastValueWhileRefreshing() async throws {
        try await withStore { store, node, _ in
            node.answer("stats.dashboard.severity") { _ in .ok(Samples.severity("healthy")) }
            let severity = store.query(Ws.Stats.Dashboard.Severity.self)
            await severity.refresh()
            let release = Beacon()
            node.answer("stats.dashboard.severity", gate: release) { _ in .ok(Samples.severity("error")) }
            let refresh = Task { await severity.refresh() }
            #expect(await node.received("stats.dashboard.severity", count: 2).wait())
            #expect(severity.isFetching)
            #expect(severity.value?.stats.overallStatus == "healthy")
            release.fire()
            await refresh.value
            #expect(!severity.isFetching)
            #expect(severity.value?.stats.overallStatus == "error")
        }
    }

    /// Worth: a mutation refetches the observed queries it names, and only those.
    @Test func mutationsInvalidateRelatedQueries() async throws {
        try await withStore { store, node, _ in
            let name = Shared("Photos")
            node.answer("storage.vault.list") { _ in .ok(["vaults": [Samples.vault(id: 1, name: name.value)]]) }
            node.answer("storage.vault.update") { payload in
                name.value = payload["name"]?.stringValue ?? name.value
                return .ok(["vault": Samples.vault(id: 1, name: name.value)])
            }
            let list = store.query(Ws.Storage.Vault.List.self)
            let unrelated = store.query(Ws.Stats.Dashboard.Severity.self)
            node.answer("stats.dashboard.severity") { _ in .ok(Samples.severity("healthy")) }
            let observer = Task { await list.observe() }
            let other = Task { await unrelated.observe() }
            #expect(await until { list.value != nil && unrelated.value != nil })

            let result = await store.perform(Ws.Storage.Vault.Update.self, .init(id: 1, name: .value("Pictures")),
                                             invalidating: ["storage.vault"])
            guard case .success(let response) = result else { throw TestFailure("update failed: \(result)") }
            #expect(response.vault.name == "Pictures")
            // The observed list refetches by itself; the unrelated query doesn't.
            #expect(await until { list.value?.vaults.first?.name == "Pictures" })
            #expect(node.count(of: "storage.vault.list") == 2)
            #expect(node.count(of: "stats.dashboard.severity") == 1)
            observer.cancel()
            other.cancel()
            _ = await (observer.value, other.value)
        }
    }

    @Test func invalidationDuringAReadRefetchesAfterThatAnswer() async throws {
        try await withStore { store, node, _ in
            let command = "storage.vault.list"
            let release = Beacon()
            node.answer(command, gate: release) { _ in .ok(["vaults": [Samples.vault(id: 1, name: "Old")]]) }
            let list = store.query(Ws.Storage.Vault.List.self)
            let observer = Task { await list.observe() }
            defer { observer.cancel() }
            try #require(await node.received(command, count: 1).wait())

            list.invalidate()
            list.invalidate()
            node.answer(command) { _ in .ok(["vaults": [Samples.vault(id: 1, name: "New")]]) }
            release.fire()

            #expect(await until { list.value?.vaults.first?.name == "New" })
            #expect(node.count(of: command) == 2)
        }
    }

    /// Worth: polling runs only while a view observes the query and the app is active, catches up at once when the
    /// app comes back, and stops when the last view goes away.
    @Test func pollsOnlyWhileObservedAndActive() async throws {
        try await withStore { store, node, clock in
            let command = "stats.dashboard.severity"
            node.answer(command) { _ in .ok(Samples.severity("healthy")) }
            let severity = store.query(Ws.Stats.Dashboard.Severity.self)
            let interval = Duration.milliseconds(60)
            let observer = Task { await severity.observe(polling: interval) }

            /// One interval passes with the poller asleep: it fetches once more.
            func poll() async {
                #expect(await clock.whenSleepers(1).wait(), "the poller waits for its next turn")
                let before = node.count(of: command)
                clock.advance(by: interval)
                #expect(await node.received(command, count: before + 1).wait(), "the poller fetched")
            }

            #expect(await node.received(command, count: 1).wait(), "the view's first fetch")
            for _ in 0..<3 { await poll() }

            // The app resigns active: the poller is gone, and time passing fetches nothing.
            #expect(await clock.whenSleepers(1).wait())
            store.isActive = false
            #expect(clock.sleepers == 0, "no poller waits")
            let paused = node.count(of: command)
            clock.advance(by: .milliseconds(250))
            #expect(node.count(of: command) == paused)

            // Back: the overdue value is fetched at once (no time passes), then polling continues.
            store.isActive = true
            #expect(await node.received(command, count: paused + 1).wait(), "fetched at once")
            for _ in 0..<3 { await poll() }

            // No view observes it any more: polling stops.
            #expect(await clock.whenSleepers(1).wait())
            observer.cancel()
            await observer.value
            #expect(clock.sleepers == 0, "no poller waits")
            let stopped = node.count(of: command)
            clock.advance(by: .milliseconds(250))
            #expect(node.count(of: command) == stopped)
        }
    }

    /// Worth: a typed denial (`denied`) fails the query with the daemon's message instead of looking like an outage.
    @Test func typedDenialsFailTheQuery() async throws {
        try await withStore { store, node, _ in
            node.answer("stats.dashboard.overview") { _ in .refuse("Permission denied: admin.stats.view", code: "denied") }
            let overview = store.query(Ws.Stats.Dashboard.Overview.self, .init())
            await overview.refresh()
            guard case .failed(.denied(let message)) = overview.state else {
                throw TestFailure("expected a denial, got \(overview.state)")
            }
            #expect(message.contains("admin.stats.view"))
        }
    }

    /// Worth: a page that shows a refusal in its own place observes the query anew each time it changes places. Loading in
    /// between, and a refusal counted as no answer, made the Overview of a server without health access ask without end.
    @Test func aRefusalStaysWhileItIsAskedAgain() async throws {
        try await withStore { store, node, clock in
            let command = "stats.dashboard.severity"
            node.answer(command) { _ in .refuse("Stats access is required.", code: "denied") }
            let severity = store.query(Ws.Stats.Dashboard.Severity.self)
            await severity.refreshIfStale()
            #expect(severity.error == .denied("Stats access is required."))
            // The page in its place appears and observes the query anew, again and again: none asks before its turn.
            for _ in 0..<5 {
                let page = Task { await severity.observe(polling: store.configuration.staleAfter) }
                #expect(await clock.whenSleepers(1).wait(), "the poller waits for its turn")
                page.cancel()
                await page.value
            }
            #expect(node.count(of: command) == 1)

            clock.advance(by: store.configuration.staleAfter)
            let release = Beacon()
            node.answer(command, gate: release) { _ in .refuse("Stats access is required.", code: "denied") }
            let again = Task { await severity.refreshIfStale() }
            #expect(await node.received(command, count: 2).wait())
            #expect(severity.error == .denied("Stats access is required."), "no loading in between")
            release.fire()
            await again.value
            #expect(severity.error == .denied("Stats access is required."))

            // Granted meanwhile: whatever invalidates it, or the next poll, shows the value.
            node.answer(command) { _ in .ok(Samples.severity("healthy")) }
            severity.invalidate()
            await severity.refreshIfStale()
            #expect(severity.value?.stats.overallStatus == "healthy")
            #expect(severity.error == nil)
        }
    }

    /// Worth: the last value stays through a disconnect, with the failed refresh reported next to it.
    @Test func keepsDataThroughADisconnect() async throws {
        try await withStore { store, node, _ in
            node.answer("storage.vault.list") { _ in .ok(["vaults": [Samples.vault(id: 1, name: "Photos")]]) }
            let list = store.query(Ws.Storage.Vault.List.self)
            await list.refresh()
            node.stop()
            store.connectionChanged(online: false)
            #expect(!store.isConnected)
            await list.refresh()
            #expect(list.value?.vaults.count == 1)
            #expect(list.refreshError == .disconnected || list.refreshError == .timeout)
        }
    }

    /// Worth: the page saying "Can't reach the server" beside a switcher that says it is online, or one slow answer among
    /// others putting a server that talks offline.
    @Test func aConnectedServerThatGivesNoAnswerIsAway() async throws {
        try await withStore { store, node, _ in
            node.answer("storage.vault.list") { _ in .fail(.timeout) }
            node.answer("stats.dashboard.severity") { _ in .refuse("Permission denied", code: "denied") }
            let list = store.query(Ws.Storage.Vault.List.self), severity = store.query(Ws.Stats.Dashboard.Severity.self)
            #expect(store.reach == .answers)
            await list.refresh()
            #expect(store.reach == .away)
            #expect(store.isConnected)
            // A refusal is an answer.
            await severity.refresh()
            #expect(store.reach == .answers)
            // Another answer came while this one was waited for.
            let gate = Beacon()
            node.answer("storage.vault.list", gate: gate) { _ in .fail(.timeout) }
            let waiting = Task { await list.refresh() }
            #expect(await node.received("storage.vault.list", count: 2).wait())
            await severity.refresh()
            gate.fire()
            await waiting.value
            #expect(list.error == .timeout)
            #expect(store.reach == .answers)
        }
    }

    /// Worth: a server that is being connected to again shown as lost, or as silent for what the last connection didn't answer.
    @Test func theConnectionTellsTheRest() async throws {
        try await withStore { store, node, _ in
            node.answer("storage.vault.list") { _ in .fail(.timeout) }
            await store.query(Ws.Storage.Vault.List.self).refresh()
            store.connectionChanged(online: false, connecting: true)
            #expect(store.reach == .connecting)
            store.connectionChanged(online: false)
            #expect(store.reach == .away)
            store.connectionChanged(online: true)
            #expect(store.reach == .answers)
        }
    }

    /// Worth: a confirmation the view already took is answered without asking; any other is asked, and accepting
    /// resends the payload with every acceptance so far.
    @Test func confirmationRoundTrip() async throws {
        try await withStore { store, node, _ in
            node.answer("storage.vault.remove") { payload in
                if payload["accept_key_loss"]?.boolValue != true {
                    return .refuse("The key of “Photos” was never exported.", code: "vault_upstream_key_loss")
                }
                if payload["now"]?.boolValue == true, payload["confirm_now"]?.boolValue != true {
                    return .refuse("Delete “Photos” now?", code: "vault_delete_now")
                }
                return .ok(["deletion": .null])
            }
            node.answer("storage.vault.list") { _ in .ok(["vaults": []]) }
            let list = store.query(Ws.Storage.Vault.List.self)
            await list.refresh()

            // Delete now, typed name given in the view (vault_delete_now pre-accepted); the key loss is asked.
            let first = await store.perform(Ws.Storage.Vault.Remove.self, .init(id: 1, now: true),
                                            invalidating: ["storage.vault"], accepting: ["vault_delete_now"])
            guard case .needsConfirmation(let request) = first else { throw TestFailure("expected a question") }
            #expect(request.code == "vault_upstream_key_loss")
            #expect(request.message.contains("never exported"))
            #expect(request.isAcceptable)
            #expect(request.confirmation?.acceptField == "accept_key_loss")

            let second = await store.accept(request)
            guard case .success = second else { throw TestFailure("expected success, got \(second)") }
            let sent = node.payloads(of: "storage.vault.remove")
            // Asked, accepted key loss (resent), then delete-now answered from the view's acceptance (resent).
            #expect(sent.count == 4)
            #expect(sent.last?["accept_key_loss"]?.boolValue == true)
            #expect(sent.last?["confirm_now"]?.boolValue == true)
            #expect(list.isStale)
        }
    }

    /// Worth: the mutation object the views use presents the daemon's question and resends once confirmed.
    @Test func mutationObjectPresentsTheConfirmation() async throws {
        try await withStore { store, node, _ in
            node.answer("storage.vault.remove") { payload in
                payload["confirm_now"]?.boolValue == true
                    ? .ok(["deletion": .null]) : .refuse("Delete “Photos” now?", code: "vault_delete_now")
            }
            let remove = NodeMutation(Ws.Storage.Vault.Remove.self, on: store, invalidating: ["storage.vault"])
            #expect(await remove.run(.init(id: 1, now: true)) == nil)
            #expect(remove.confirmation?.message == "Delete “Photos” now?")
            #expect(await remove.confirm() != nil)
            #expect(remove.confirmation == nil)
            if case .succeeded = remove.phase {} else { Issue.record("expected success") }
        }
    }
}

/// A node answering typed requests from scripted JSON, decoded with the contract's own types; refusals go through
/// `WsError.classify` as an ERROR frame would. `stop()` makes it unreachable. A test can hold an answer until it opens
/// a gate (``answer(_:gate:_:)``) and wait for the node to receive a request (``received(_:count:)``).
final class ScriptedNode: NodeTransport {
    enum Reply: Sendable {
        case ok(JSONValue)
        case refuse(String, code: String)
        /// An error as the client would have decoded it (a step-up with its data).
        case fail(WsError)
    }

    typealias Responder = @Sendable (JSONValue) -> Reply

    private struct State {
        var responders: [String: (gate: Beacon?, respond: Responder)] = [:]
        var sent: [(command: String, payload: JSONValue)] = []
        var stopped = false
        var watchers: [(command: String, count: Int, beacon: Beacon)] = []
    }

    private let state = Mutex(State())

    func answer(_ command: String, _ respond: @escaping Responder) {
        state.withLock { $0.responders[command] = (nil, respond) }
    }

    /// Answers `command` only once `gate` fired (or after its safety bound).
    func answer(_ command: String, gate: Beacon, _ respond: @escaping Responder) {
        state.withLock { $0.responders[command] = (gate, respond) }
    }

    /// Fires once the node has received `command` at least `count` times (at once if it has).
    func received(_ command: String, count: Int) -> Beacon {
        let beacon = Beacon()
        let now = state.withLock { state in
            if state.sent.count(where: { $0.command == command }) >= count { return true }
            state.watchers.append((command, count, beacon))
            return false
        }
        if now { beacon.fire() }
        return beacon
    }

    func payloads(of command: String) -> [JSONValue] {
        state.withLock { $0.sent.filter { $0.command == command }.map(\.payload) }
    }

    func count(of command: String) -> Int { payloads(of: command).count }

    /// What `capabilitySupport` answers (unknown when unset).
    let capabilities = Mutex<[String: ProtocolSupport]>([:])

    func capabilitySupport(_ capability: WsCapability) async -> ProtocolSupport {
        capabilities.withLock { $0[capability.rawValue] } ?? .unknown
    }

    /// What `commandSupport` answers (unknown when unset).
    let commands = Mutex<[String: ProtocolSupport]>([:])

    func commandSupport(_ command: WsCommand) async -> ProtocolSupport {
        commands.withLock { $0[command.rawValue] } ?? .unknown
    }

    func stop() { state.withLock { $0.stopped = true } }

    func send<R: WsRequest>(_ request: R.Type, payload: R.Payload) async throws(WsError) -> R.Response {
        let command = R.command.rawValue
        let json: JSONValue
        do {
            json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(payload))
        } catch {
            throw .error("\(command): payload didn't encode: \(error)")
        }
        let data = try await respond(command, json)
        do {
            return try JSONDecoder().decode(R.Response.self, from: JSONEncoder().encode(data))
        } catch {
            throw .contractMismatch("\(command): \(error)")
        }
    }

    /// The secret-bearing path: the payload's JSON as sent, and the answer as a whole OK frame, like the client's.
    func sendSensitive(_ command: WsCommand, payload: SecretBytes) async throws(WsError) -> SecretBytes {
        let name = command.rawValue
        let json: JSONValue
        do {
            json = try payload.withUnsafeBytes { try JSONDecoder().decode(JSONValue.self, from: Data($0)) }
        } catch {
            throw .error("\(name): payload isn't JSON: \(error)")
        }
        let data = try await respond(name, json)
        let frame: JSONValue = ["command": .string(name + ".response"), "status": "OK", "data": data]
        do {
            return SecretBytes(try JSONEncoder().encode(frame))
        } catch {
            throw .error("\(name): answer didn't encode")
        }
    }

    private func respond(_ command: String, _ json: JSONValue) async throws(WsError) -> JSONValue {
        let (stopped, scripted, met) = state.withLock { state in
            var met: [Beacon] = []
            if !state.stopped {
                state.sent.append((command, json))
                let received = state.sent.count { $0.command == command }
                met = state.watchers.filter { $0.command == command && received >= $0.count }.map(\.beacon)
                state.watchers.removeAll { $0.command == command && received >= $0.count }
            }
            return (state.stopped, state.responders[command], met)
        }
        for beacon in met { beacon.fire() }
        if stopped { throw .disconnected }
        guard let (gate, respond) = scripted else { throw .error("no answer scripted for \(command)") }
        if let gate { _ = await gate.wait() }
        switch respond(json) {
        case .ok(let data):
            return data
        case .refuse(let message, let code):
            throw WsError.classify(status: "ERROR", error: message, refusal: .init(code: code), command: command)
                ?? .error(message)
        case .fail(let error):
            throw error
        }
    }
}

/// A value the scripted node's responders read and tests change.
final class Shared<Value: Sendable>: Sendable {
    private let storage: Synchronization.Mutex<Value>
    init(_ value: Value) { storage = .init(value) }
    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

/// Answers shaped like the contract's models.
enum Samples {
    static func vault(id: Int64, name: String) -> JSONValue {
        [
            "id": .integer(id), "name": .string(name), "slug": .string(name.lowercased()), "fuse_name": .null,
            "effective_fuse_name": .string(name.lowercased()), "type": "local", "description": "", "quota": 0,
            "owner_id": 1, "mount_point": .string(name.lowercased()), "allow_fs_write": true, "is_active": true,
            "created_at": "2026-10-20T12:00:00Z", "owner": "admin",
        ]
    }

    static func severity(_ status: String) -> JSONValue {
        ["stats": ["overall_status": .string(status), "error_count": 0, "warning_count": 0, "checked_at": 1_790_000_000]]
    }
}
