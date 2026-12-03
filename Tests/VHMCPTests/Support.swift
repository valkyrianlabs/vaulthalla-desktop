import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHMCP
import VHTransport

/// Tests that need a real boundary (the TLS stack, the Keychain) run only with `VH_INTEGRATION_TESTS=1`.
enum Integration {
    static let enabled = ProcessInfo.processInfo.environment["VH_INTEGRATION_TESTS"] == "1"
}

// MARK: - Deterministic hand-offs

/// Continuations parked by id, kept inside their owner's lock, with the ids whose task was cancelled before it parked
/// (the cancellation handler can run first).
struct ParkingLot {
    private var parked: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var cancelledEarly: Set<UUID> = []

    var count: Int { parked.count }

    /// Parks `continuation` (true), or resumes it with false at once when its task was already cancelled.
    @discardableResult
    mutating func park(_ id: UUID, _ continuation: CheckedContinuation<Bool, Never>) -> Bool {
        if cancelledEarly.remove(id) != nil {
            continuation.resume(returning: false)
            return false
        }
        parked[id] = continuation
        return true
    }

    /// The task of `id` was cancelled: resumes it with false, or remembers it if it hasn't parked yet.
    mutating func cancel(_ id: UUID) {
        if let continuation = parked.removeValue(forKey: id) {
            continuation.resume(returning: false)
        } else {
            cancelledEarly.insert(id)
        }
    }

    mutating func resume(_ id: UUID) {
        parked.removeValue(forKey: id)?.resume(returning: true)
    }

    mutating func resumeAll() {
        let all = parked.values
        parked = [:]
        for continuation in all { continuation.resume(returning: true) }
    }
}

/// A wait that can't hang: `operation` races a wall-clock safety net, and losing the race fails the test (the
/// operation is cancelled and left behind). Nothing under test depends on the net; in a passing run it never elapses.
enum SafetyNet {
    static let limit: Duration = .seconds(5)

    static func wait(_ what: String, limit: Duration = limit, _ operation: @escaping @Sendable () async -> Void)
        async throws
    {
        let race = Race()
        let finished = await withCheckedContinuation { continuation in
            race.start(continuation,
                       work: Task { await operation(); race.finish(true) },
                       timer: Task { try? await Task.sleep(for: limit); race.finish(false) })
        }
        if !finished { throw TestFailure("nothing happened within \(limit): \(what)") }
    }

    /// The first of the work and the timer to finish decides; the other is cancelled.
    private final class Race: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Bool, Never>?
            var tasks: [Task<Void, Never>] = []
            var result: Bool?
        }

        private let state = Mutex(State())

        func start(_ continuation: CheckedContinuation<Bool, Never>, work: Task<Void, Never>, timer: Task<Void, Never>) {
            let decided = state.withLock { state -> Bool? in
                if let result = state.result { return result }
                state.continuation = continuation
                state.tasks = [work, timer]
                return nil
            }
            guard let decided else { return }
            work.cancel()
            timer.cancel()
            continuation.resume(returning: decided)
        }

        func finish(_ value: Bool) {
            let (continuation, tasks) = state.withLock { state -> (CheckedContinuation<Bool, Never>?, [Task<Void, Never>]) in
                guard state.result == nil else { return (nil, []) }
                state.result = value
                defer {
                    state.continuation = nil
                    state.tasks = []
                }
                return (state.continuation, state.tasks)
            }
            for task in tasks { task.cancel() }
            continuation?.resume(returning: value)
        }
    }
}

/// Something that moves: whoever owns the state calls ``changed()`` after each change, and ``wait(_:until:)`` checks
/// its condition again after every one (no polling, no sleeping), bounded by ``SafetyNet``.
final class Changes: Sendable {
    private struct State {
        var version = 0
        var lot = ParkingLot()
    }

    private let state = Mutex(State())

    func changed() {
        state.withLock { state in
            state.version += 1
            state.lot.resumeAll()
        }
    }

    func wait(_ what: String, limit: Duration = SafetyNet.limit, until condition: @escaping @Sendable () -> Bool)
        async throws
    {
        try await SafetyNet.wait(what, limit: limit) { [self] in
            while !Task.isCancelled {
                let seen = state.withLock { $0.version }
                if condition() { return }
                _ = await next(after: seen)
            }
        }
    }

    /// Returns after the next change since `seen` (at once if there was one), or when cancelled.
    private func next(after seen: Int) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.withLock { state in
                    if state.version != seen {
                        continuation.resume(returning: true)
                    } else {
                        state.lot.park(id, continuation)
                    }
                }
            }
        } onCancel: {
            state.withLock { $0.lot.cancel(id) }
        }
    }
}

/// A clock that moves only when the test says (``advance(by:)``): the bridge's deadlines and polling run on it, so a
/// 200 s deadline passes in no time and a poll happens exactly when the test wants one.
final class ManualClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Swift.Duration

        func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var deadlines: [UUID: Instant] = [:]
        var lot = ParkingLot()
    }

    private let state = Mutex(State())
    /// Moves when a sleeper starts, ends or is cancelled.
    let changes = Changes()

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Swift.Duration { .zero }
    /// Tasks sleeping on the clock now.
    var sleepers: Int { state.withLock { $0.lot.count } }

    func sleep(until deadline: Instant, tolerance: Swift.Duration? = nil) async throws {
        let id = UUID()
        let woken = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.withLock { state in
                    if deadline <= state.now {
                        continuation.resume(returning: true)
                    } else if state.lot.park(id, continuation) {
                        state.deadlines[id] = deadline
                    }
                }
                changes.changed()
            }
        } onCancel: {
            state.withLock { state in
                state.deadlines[id] = nil
                state.lot.cancel(id)
            }
            changes.changed()
        }
        if !woken { throw CancellationError() }
    }

    /// Moves time on and wakes every sleeper whose deadline has come.
    func advance(by duration: Swift.Duration) {
        state.withLock { state in
            state.now = state.now.advanced(by: duration)
            for (id, deadline) in state.deadlines where deadline <= state.now {
                state.deadlines[id] = nil
                state.lot.resume(id)
            }
        }
        changes.changed()
    }

    /// Until `count` tasks sleep on the clock.
    func waitForSleepers(_ count: Int = 1, _ what: String) async throws {
        try await changes.wait(what) { [self] in sleepers >= count }
    }
}

// MARK: - A node

/// The daemon's remote MCP as `core/src/protocols/device/Mcp.cpp` and `core/usage/src/mcp/Server.cpp` serve it:
/// stateless per request, `MCP-Protocol-Version` checked when present (unknown → 400), notifications → 202,
/// `initialize` negotiating the newest supported version, `tools/list`, and `tools/call` with the destructive gate's
/// structured `needs_confirmation`. Tests script the catalog, the versions, outages, held calls and the device keys the
/// node accepts.
final class FakeDaemon: Sendable {
    struct State {
        var tools: [JSONValue]
        var versions = ["2025-11-25", "2025-06-18", "2025-03-26"]
        var online = true
        /// `tools/call` waits until its request is cancelled (a slow command; ``held``).
        var holdCalls = false
        var held = ParkingLot()
        /// Tool calls that reached the daemon: (tool, arguments).
        var calls: [(name: String, arguments: JSONValue)] = []
        var methods: [String] = []
        var headers: [String?] = []
        var cancelledCalls = 0
        var callsStarted = 0
        /// Answer every POST with 404, as a daemon without `/mcp`.
        var missingEndpoint = false
        /// The device's scope (server 1.23): a call above it gets the daemon's ceiling refusal (`Catalog.cpp`).
        var ceiling: String?
        /// The server presents a key other than the pinned one: the client's handshake fails before anything is sent.
        var wrongServerKey = false
        /// The device keys (device ids) the node accepts; a request with another key is refused (403) before it
        /// reaches the daemon. nil: any key. Empty: none (every key revoked).
        var acceptedKeys: Set<String>?
        /// The key each request presented, in order (requests through a ``FakeTransport`` that presents one).
        var presentedKeys: [String] = []
    }

    let name: String
    let state: Mutex<State>
    /// Moves after every request and state change.
    let changes = Changes()

    init(name: String, tools: [JSONValue]) {
        self.name = name
        self.state = Mutex(State(tools: tools))
    }

    var calls: [(name: String, arguments: JSONValue)] { state.withLock { $0.calls } }
    var methods: [String] { state.withLock { $0.methods } }
    var headers: [String?] { state.withLock { $0.headers } }
    var cancelledCalls: Int { state.withLock { $0.cancelledCalls } }
    var callsStarted: Int { state.withLock { $0.callsStarted } }
    var presentedKeys: [String] { state.withLock { $0.presentedKeys } }

    func set(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
        changes.changed()
    }

    /// Holds a `tools/call` until its task is cancelled (false) or the test releases it (true).
    func hold() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.withLock { state in
                    state.callsStarted += 1
                    state.held.park(id, continuation)
                }
                changes.changed()
            }
        } onCancel: {
            state.withLock { $0.held.cancel(id) }
        }
    }

    /// One POST to `/mcp`.
    func respond(_ message: JSONValue, protocolVersion: String?) -> (status: Int, body: JSONValue?) {
        defer { changes.changed() }
        let versions = state.withLock { state in
            state.methods.append(message["method"]?.stringValue ?? "?")
            state.headers.append(protocolVersion)
            return state.missingEndpoint ? [] : state.versions
        }
        if versions.isEmpty { return (404, nil) }
        if let protocolVersion, !versions.contains(protocolVersion) {
            return (400, RPC.error(id: .null, code: -32600, message: "Unsupported MCP-Protocol-Version: \(protocolVersion)"))
        }
        guard let id = message["id"] else { return (202, nil) }
        let params = message["params"] ?? [:]
        switch message["method"]?.stringValue {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue ?? ""
            let version = versions.contains(requested) ? requested : versions[0]
            return (200, RPC.response(id: id, result: [
                "protocolVersion": .string(version), "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "vaulthalla", "version": "test"],
            ]))
        case "tools/list":
            return (200, RPC.response(id: id, result: ["tools": .array(state.withLock { $0.tools })]))
        case "tools/call":
            return (200, call(id: id, params: params))
        default:
            return (200, RPC.error(id: id, code: -32601, message: "Method not found"))
        }
    }

    private func call(id: JSONValue, params: JSONValue) -> JSONValue {
        let name = params["name"]?.stringValue ?? ""
        let arguments = params["arguments"] ?? [:]
        guard let tool = state.withLock({ $0.tools.first { $0["name"]?.stringValue == name } }) else {
            return RPC.error(id: id, code: -32602, message: "Unknown tool: \(name)")
        }
        state.withLock { $0.calls.append((name, arguments)) }
        if let ceiling = state.withLock({ $0.ceiling }), tool["annotations"]?["readOnlyHint"] != true {
            return RPC.response(id: id, result: Self.ceilingRefused(tool: name, ceiling: ceiling))
        }
        if tool["annotations"]?["destructiveHint"] == true, arguments["confirm"]?["destructive"] != true {
            return RPC.response(id: id, result: Self.needsConfirmation(tool: name))
        }
        return RPC.response(id: id, result: [
            "content": [["type": "text", "text": .string("\(self.name) ran \(name)")]],
            "isError": false,
        ])
    }

    /// The daemon's answer to a call above the device's scope: an error result, nothing run.
    static func ceilingRefused(tool: String, ceiling: String) -> JSONValue {
        let limit = ceiling == "write" ? "may read and change, but not run destructive commands" : "is read-only"
        return [
            "content": [["type": "text", "text": .string("This connection \(limit), and vh \(tool) is a write command: "
                + "nothing was run. Whoever connected this app can reconnect it with wider access.")]],
            "isError": true,
            "_meta": ["vaulthalla/ceiling_refused": ["command": .string(tool), "effect": "write",
                                                    "ceiling": .string(ceiling)]],
        ]
    }

    static func needsConfirmation(tool: String) -> JSONValue {
        let structured: JSONValue = [
            "needs_confirmation": "destructive", "confirm_options": ["destructive"], "command": "vh vault delete",
            "message": "vault delete is destructive.",
            "how_to_confirm": .string("Nothing was changed. ... call \(tool) again with \"confirm\": {\"destructive\": true}"),
        ]
        return ["content": [["type": "text", "text": "{...}"]], "structuredContent": structured, "isError": true]
    }
}

/// The catalog shapes `core/usage/src/mcp/Catalog.cpp` emits.
enum Catalog {
    static func annotations(_ effect: String, title: String) -> JSONValue {
        [
            "title": .string(title), "readOnlyHint": .bool(effect == "read"),
            "destructiveHint": .bool(effect == "destructive"), "idempotentHint": .bool(effect == "read"),
            "openWorldHint": false,
        ]
    }

    static func runSchema() -> JSONValue {
        [
            "type": "object",
            "properties": [
                "command": ["type": "string", "minLength": 1, "description": "The vh command line without 'vh'."],
                "confirm": ["type": "object", "additionalProperties": ["type": ["boolean", "string"]]],
            ],
            "required": ["command"], "additionalProperties": false,
        ]
    }

    static let vhRead: JSONValue = [
        "name": "vh_read", "title": "Run a read-only vh command", "description": "Runs a read-only vh command.",
        "inputSchema": runSchema(), "annotations": annotations("read", title: "Run a read-only vh command"),
    ]
    static let vhRun: JSONValue = [
        "name": "vh_run", "title": "Run a vh command", "description": "Runs any vh command available to agents.",
        "inputSchema": runSchema(), "annotations": annotations("destructive", title: "Run a vh command"),
    ]
    static let vaultsDelete: JSONValue = [
        "name": "vaults_delete", "title": "Delete a vault", "description": "Deletes a vault. Destructive.",
        "inputSchema": [
            "type": "object",
            "properties": ["name": ["type": "string"], "confirm": ["type": "object"]],
            "required": ["name"], "additionalProperties": false,
        ],
        "annotations": annotations("destructive", title: "vh vault delete"),
    ]
    /// Never offered by a real daemon (D4); the bridge must drop it anyway.
    static let keyExport: JSONValue = [
        "name": "vault_keys_export", "description": "Exports a key.", "inputSchema": ["type": "object"],
        "annotations": annotations("read", title: "export"),
    ]
    /// Declares `node` itself: can't be routed unambiguously.
    static let declaresNode: JSONValue = [
        "name": "cluster_info", "description": "Has a node argument.",
        "inputSchema": ["type": "object", "properties": ["node": ["type": "string"]]],
    ]
    /// A daemon's own tool named like the bridge's.
    static let nodesList: JSONValue = ["name": "nodes_list", "inputSchema": ["type": "object"]]

    static let standard = [vhRead, vhRun, vaultsDelete]
}

/// An in-memory `/mcp` failing the way `DeviceHTTPClient` does: an offline node like a refused connection, a server
/// with another key as a pin mismatch (nothing sent), a key the node doesn't accept as `.forbidden` (URLSession hands
/// over no 403 body). `presenting`: the device key (its id) this transport's identity carries.
struct FakeTransport: NodeMCPTransport {
    let daemon: FakeDaemon
    var presenting: String?

    func post(_ message: JSONValue, protocolVersion: String?) async throws(DeviceHTTPError)
        -> (status: Int, body: JSONValue?)
    {
        let (online, wrongServerKey) = daemon.state.withLock { ($0.online, $0.wrongServerKey) }
        guard online else { throw .transport("Could not connect to the server.") }
        guard !wrongServerKey else { throw .pinMismatch(observedSPKISHA256: Data(repeating: 9, count: 32)) }
        if let presenting {
            let accepted = daemon.state.withLock { state in
                state.presentedKeys.append(presenting)
                return state.acceptedKeys.map { $0.contains(presenting) } ?? true
            }
            daemon.changes.changed()
            guard accepted else { throw .forbidden }
        }
        if message["method"] == "tools/call", daemon.state.withLock({ $0.holdCalls }) {
            guard await daemon.hold() else {
                daemon.set { $0.cancelledCalls += 1 }
                throw .cancelled
            }
        }
        return daemon.respond(message, protocolVersion: protocolVersion)
    }

    func invalidate() {}
}

struct FakeConnector: NodeMCPConnector {
    let daemons: [NodeID: FakeDaemon]
    /// What every node announced for `device.mcp` (nil: the protocol default, unknown).
    var mcp: ProtocolSupport? = nil

    func support(for capability: WsCapability, of node: Node) async -> ProtocolSupport {
        capability == .deviceMCP ? (mcp ?? .unknown) : .unknown
    }

    func connect(_ node: Node, idleTimeout: Duration) async throws(NodeConnectFailure) -> any NodeMCPTransport {
        guard case .paired = node.pairing else { throw .notPaired }
        guard let daemon = daemons[node.id] else { throw .missingKey }
        return FakeTransport(daemon: daemon)
    }
}

/// A node registry in a temporary directory, removed by ``remove()``. The test plays the credential owner, which
/// writes it (``writer``, holding the lease: a non-blocking lock on a file of its own); the bridge gets the read-only
/// ``store`` every consumer has.
struct TempRegistry {
    let directory: URL
    let lease: CredentialLease
    let writer: NodeStore
    let store: NodeStore

    init() {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "vh-mcp-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        let fileURL = directory.appending(path: "nodes.json")
        lease = CredentialLease(forRegistry: fileURL, holder: "test")
        try? lease.acquire()
        writer = NodeStore(fileURL: fileURL, lease: lease)
        store = NodeStore(fileURL: fileURL)
    }

    func remove() {
        lease.release()
        try? FileManager.default.removeItem(at: directory)
    }

    static func paired(_ id: String, name: String, host: String = "127.0.0.1", port: UInt16 = 36972,
                       pin: Data = Data(repeating: 7, count: 32),
                       deviceID: String = String(repeating: "ab", count: 32)) -> Node {
        Node(id: NodeID(rawValue: id), displayName: name, endpoint: NodeEndpoint(host: host, port: port),
             pairing: .paired(serverSPKISHA256: pin, deviceID: deviceID, since: .now),
             isNamedByUser: true)
    }
}

// MARK: - A client

/// Drives an `MCPBridge` as a client would: lines in, the messages it writes collected. Every wait is for a message
/// the bridge writes (``changes``), never for time to pass.
final class Client: Sendable {
    private final class Written: Sendable {
        let items = Mutex<[JSONValue]>([])
    }

    let bridge: MCPBridge
    /// Moves after every message the bridge writes.
    let changes = Changes()
    /// How long a wait for an answer may take before the test fails: the safety net for in-memory nodes, longer for
    /// the integration test's real TLS (endpoint selection and handshakes take seconds on a slow runner).
    let waitLimit: Duration
    private let written = Written()
    private let nextID = Mutex<Int64>(100)

    init(registry: NodeStore, connector: any NodeMCPConnector, settings: MCPBridge.Settings = Client.settings(),
         log: BridgeLog = .silent, waitLimit: Duration = SafetyNet.limit) {
        self.waitLimit = waitLimit
        let written = self.written
        let changes = self.changes
        bridge = MCPBridge(registry: registry, connector: connector, settings: settings, log: log) { data in
            #expect(data.last == 0x0A)
            #expect(data.dropLast().contains(0x0A) == false, "one message per line")
            let message = try! JSONDecoder().decode(JSONValue.self, from: data)
            written.items.withLock { $0.append(message) }
            changes.changed()
        }
    }

    /// Short timeouts, no catalog reuse, no polling unless asked. `clock`: what deadlines and polling run on.
    static func settings(deadline: Duration? = .seconds(30), poll: Duration? = nil,
                         clock: (any Clock<Duration>)? = nil) -> MCPBridge.Settings {
        var settings = MCPBridge.Settings()
        settings.callDeadline = deadline
        settings.listTimeout = .seconds(3)
        settings.catalogMaxAge = .zero
        settings.pollInterval = poll
        settings.version = "test"
        if let clock { settings.clock = clock }
        return settings
    }

    var messages: [JSONValue] { written.items.withLock { $0 } }

    func send(_ message: JSONValue) async {
        await bridge.receive(try! JSONEncoder().encode(message))
    }

    func sendRaw(_ text: String) async {
        await bridge.receive(Data(text.utf8))
    }

    /// Sends a request and waits for its answer.
    func request(_ method: String, _ params: JSONValue = [:], id: JSONValue? = nil) async throws -> JSONValue {
        let id = id ?? .integer(nextID.withLock { value in defer { value += 1 }; return value })
        await send(["jsonrpc": "2.0", "id": id, "method": .string(method), "params": params])
        return try await answer(waitingFor: id, method)
    }

    /// The answer to `id`, waiting until the bridge writes it.
    func answer(waitingFor id: JSONValue, _ what: String = "a request") async throws -> JSONValue {
        try await changes.wait("an answer to \(what)", limit: waitLimit) { [self] in answer(to: id) != nil }
        return try #require(answer(to: id))
    }

    /// The answer to `id`, if the bridge wrote one.
    func answer(to id: JSONValue) -> JSONValue? {
        messages.first { $0["id"] == id && $0["method"] == nil }
    }

    /// Until the bridge has written `count` messages matching `predicate`.
    func wait(_ what: String, count: Int = 1, for predicate: @escaping @Sendable (JSONValue) -> Bool) async throws {
        try await changes.wait(what, limit: waitLimit) { [self] in messages.filter(predicate).count >= count }
    }

    func initialize() async throws {
        _ = try await request("initialize", [
            "protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"],
        ])
        await send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    func tools() async throws -> [JSONValue] {
        try #require(try await request("tools/list")["result"]?["tools"]?.arrayValue)
    }

    func call(_ name: String, _ arguments: JSONValue, id: JSONValue? = nil) async throws -> JSONValue {
        try await request("tools/call", ["name": .string(name), "arguments": arguments], id: id)
    }

    /// `nodes_list`'s rows.
    func nodeRows() async throws -> [JSONValue] {
        try #require(try await call("nodes_list", [:])["result"]?["structuredContent"]?["nodes"]?.arrayValue)
    }

    static func isListChanged(_ message: JSONValue) -> Bool {
        message["method"] == "notifications/tools/list_changed"
    }

    var listChangedCount: Int { messages.filter(Self.isListChanged).count }
}

extension JSONValue {
    var toolNames: [String] { arrayValue?.compactMap { $0["name"]?.stringValue } ?? [] }
    var text: String { self["content"]?.arrayValue?.first?["text"]?.stringValue ?? "" }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
