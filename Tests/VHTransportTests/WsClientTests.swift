import Foundation
import Testing
import VHContract
import VHCore
@testable import VHTransport

/// A client whose connections go to `server` in memory and whose timeouts and backoff wait on `timer`.
func memoryClient(for server: MemoryWsServer, timer: TestWsTimer = TestWsTimer(),
                  tokens: TokenStore = TokenStore()) throws -> WsClient {
    try WsClient(
        configuration: .init(endpoint: NodeEndpoint(host: "127.0.0.1", port: 1), security: .plaintext,
                             reconnect: ReconnectPolicy(base: .milliseconds(20), cap: .milliseconds(80)),
                             connectTimeout: .seconds(2)),
        tokens: tokens, link: server.makeLink, timer: timer, monitorsPath: false)
}

/// Runs `body` with an in-memory server and a client for it, and closes the client.
private func withServer(timer: TestWsTimer = TestWsTimer(),
                        _ body: (MemoryWsServer, WsClient) async throws -> Void) async throws {
    let server = MemoryWsServer()
    let ws = try memoryClient(for: server, timer: timer)
    try await body(server, ws)
    await ws.close()
}

/// The ws client's envelope, correlation, refusals, timeouts, cancellation, reconnects, notices and token, against
/// the daemon's Router in memory (``MemoryWsServer``) on a hand-moved timer (``TestWsTimer``).
///
/// Worth (every test here): catches answers given to the wrong request, a refusal mapped to the wrong error, a
/// timeout reported as a failure (or a late answer lost), a cancelled or dropped request left waiting, no reconnect
/// after a drop, a lost server notice, and a token not carried or not rotated.
@Suite struct WsClientTests {
    @Test func correlatesOutOfOrderAnswers() async throws {
        try await withServer { server, ws in
            let contract = Task { try await ws.send(Ws.Meta.Contract.Get.self) }
            let group = Task { try await ws.send(Ws.Group.Get.self, payload: .init(id: 7)) }

            let a = try #require(await server.next())
            let b = try #require(await server.next())
            let (contractRequest, groupRequest) = a.command == "meta.contract.get" ? (a, b) : (b, a)
            #expect(contractRequest.frame["payload"] == .null)
            #expect(groupRequest.frame["payload"] == ["id": 7])
            #expect(contractRequest.frame["token"] == nil)
            #expect(contractRequest.requestId != groupRequest.requestId)

            // Answer the later request first.
            groupRequest.ok(["group": [
                "id": 7, "name": "ops", "description": .null, "created_at": "2026-10-20 12:00:00", "members": [],
            ]])
            contractRequest.ok(["contract_version": 2, "contract_hash": "c", "ws_hash": .string(WsContract.wsHash),
                                "models_hash": .string(WsContract.modelsHash)])

            #expect(try await settled(group).get().group.name == "ops")
            #expect(try await settled(contract).get().wsHash == WsContract.wsHash)
        }
    }

    @Test(arguments: [
        ("denied", "Not allowed", WsError.denied("Not allowed")),
        ("not_found", "No such group", .notFound("No such group")),
        ("invalid", "Bad name", .invalid("Bad name")),
        ("conflict", "Exists", .conflict("Exists")),
        ("user_delete", "Delete alice and her 2 vaults?", .needsConfirmation(code: "user_delete",
                                                                            message: "Delete alice and her 2 vaults?")),
        (nil, "You do not have permission to do that", .denied("You do not have permission to do that")),
        (nil, "Rate limit exceeded. Try again in 3s.", .error("Rate limit exceeded. Try again in 3s.")),
    ] as [(String?, String, WsError)])
    func mapsRefusals(code: String?, message: String, expected: WsError) async throws {
        try await withServer { server, ws in
            let payload = Ws.Auth.User.Delete.Payload(id: 2, transferTo: .null)
            let reply = Task { try await ws.send(Ws.Auth.User.Delete.self, payload: payload) }
            let request = try #require(await server.next())
            #expect(request.frame["payload"] == ["id": 2, "transfer_to": .null])
            request.refuse(message, code: code)
            await #expect(throws: expected) { try await settled(reply).get() }
        }
    }

    @Test func mapsUnauthorized() async throws {
        try await withServer { server, ws in
            let reply = Task { try await ws.send(Ws.Meta.Contract.Get.self) }
            try #require(await server.next()).refuse("You must be authenticated to perform this action.",
                                                     status: "UNAUTHORIZED")
            await #expect(throws: WsError.unauthorized("You must be authenticated to perform this action.")) {
                try await settled(reply).get()
            }
        }
    }

    @Test func reportsAnswersThatBreakTheContract() async throws {
        try await withServer { server, ws in
            let reply = Task { try await ws.send(Ws.Meta.Contract.Get.self) }
            try #require(await server.next()).ok(["contract_version": 1])
            await #expect {
                try await settled(reply).get()
            } throws: { error in
                guard case WsError.contractMismatch(let detail) = error else { return false }
                return detail.contains("meta.contract.get") && detail.contains("missing")
            }
        }
    }

    @Test func timeoutMeansNoAnswerYetAndTheLateAnswerIsUnsolicited() async throws {
        let timer = TestWsTimer()
        try await withServer(timer: timer) { server, ws in
            let unsolicited = await ws.unsolicitedMessages()
            let reply = Task { try await ws.send(command: "stats.slow", payload: [:], timeout: .seconds(100)) }
            let request = try #require(await server.next())
            timer.advance(by: .seconds(100))  // the request's own timeout, on the test's timer
            await #expect(throws: WsError.timeout) { try await settled(reply).get() }

            request.ok(["late": true])
            let late = await first(unsolicited) { $0.requestId == request.requestId }
            #expect(late?.data == ["late": true])
        }
    }

    @Test func cancellingTheTaskCancelsTheRequest() async throws {
        try await withServer { server, ws in
            let task = Task { try await ws.send(command: "fs.dir.list", payload: ["vault_id": 1]) }
            let request = try #require(await server.next())
            task.cancel()
            await #expect(throws: WsError.cancelled) { try await settled(task).get() }

            // The request is forgotten: its answer no longer resolves anything.
            let unsolicited = await ws.unsolicitedMessages()
            request.ok()
            #expect(await first(unsolicited) { $0.requestId == request.requestId } != nil)
        }
    }

    @Test func connectionLossFailsPendingRequestsAndReconnects() async throws {
        let timer = TestWsTimer()
        try await withServer(timer: timer) { server, ws in
            let states = await ws.states()
            let reply = Task { try await ws.send(command: "fs.dir.list", payload: [:]) }
            _ = try #require(await server.next())
            server.dropConnections()
            await #expect(throws: WsError.disconnected) { try await settled(reply).get() }

            // Backoff (no new connection before it passes), then a new connection on which requests work again.
            let reconnecting = await first(states) {
                if case .reconnecting = $0 { return true }
                return false
            }
            #expect(reconnecting != nil)
            #expect(server.opened == 1)
            timer.advance(by: .milliseconds(80))  // the backoff's cap
            #expect(await first(states) { $0 == .connected } != nil)
            #expect(server.opened == 2)

            let again = Task { try await ws.send(command: "fs.dir.list", payload: [:]) }
            try #require(await server.next()).ok(["files": []])
            #expect(try await settled(again).get() == ["files": []])
        }
    }

    @Test func deliversServerNotices() async throws {
        try await withServer { server, ws in
            let unsolicited = await ws.unsolicitedMessages()
            await ws.connect()
            #expect(await first(await ws.states()) { $0 == .connected } != nil)

            server.broadcast(["command": "error", "status": "parse_error", "message": "Invalid JSON"])
            let notice = try #require(await first(unsolicited) { _ in true })
            #expect(notice.command == "error")
            #expect(notice.status == "parse_error")
            #expect(notice.message == "Invalid JSON")
            #expect(notice.requestId == nil)
        }
    }

    @Test func closeFailsPendingRequestsAndStops() async throws {
        let server = MemoryWsServer()
        let ws = try memoryClient(for: server)
        let reply = Task { try await ws.send(command: "fs.dir.list", payload: [:]) }
        _ = try #require(await server.next())
        await ws.close()
        await #expect(throws: WsError.disconnected) { try await settled(reply).get() }
        #expect(await ws.connectionState == .idle)
    }

    @Test func carriesAndRotatesTheEnvelopeToken() async throws {
        let server = MemoryWsServer()
        let tokens = TokenStore(token: "first")
        let ws = try memoryClient(for: server, tokens: tokens)
        let reply = Task { try await ws.send(command: "auth.refresh", payload: .null) }
        let request = try #require(await server.next())
        #expect(request.frame["token"] == "first")
        request.ok(["user": [:]], token: "second")
        _ = try await settled(reply).get()
        #expect(tokens.token == "second")
        await ws.close()
    }

    @Test(arguments: ["example.com", "10.0.0.1", "fe80::1", "localhost.example.com"])
    func refusesPlaintextBeyondLoopback(host: String) {
        #expect(throws: WsClient.ConfigurationError.plaintextRequiresLoopback(host: host)) {
            try WsClient(configuration: .init(endpoint: NodeEndpoint(host: host), security: .plaintext))
        }
    }

    @Test(arguments: ["127.0.0.1", "127.8.9.10", "::1", "localhost", "LOCALHOST"])
    func allowsPlaintextOnLoopback(host: String) throws {
        _ = try WsClient(configuration: .init(endpoint: NodeEndpoint(host: host), security: .plaintext))
    }

    @Test func backoffGrowsWithJitterUpToTheCap() {
        let policy = ReconnectPolicy(base: .milliseconds(500), cap: .seconds(30))
        for attempt in 1...12 {
            let ceiling = min(Duration.seconds(30), .milliseconds(500) * (1 << (attempt - 1)))
            let delay = policy.delay(attempt: attempt)
            #expect(delay >= ceiling / 2 && delay <= ceiling)
        }
    }
}
