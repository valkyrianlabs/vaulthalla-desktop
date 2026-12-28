import Darwin
import Foundation
import Synchronization
import Testing
import VHCore
@testable import VHAgentWire

struct Accept: PeerCheck {
    func refusal(_ peer: AgentPeer) -> String? { nil }
}

struct Refuse: PeerCheck {
    func refusal(_ peer: AgentPeer) -> String? { "not ours" }
}

/// Sleeps end at once: a handler racing it always loses (the timeout path) without waiting.
struct ImmediateClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by d: Duration) -> Instant { Instant(offset: offset + d) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {}
}

func socketPair() -> (Int32, Int32) {
    var fds: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    return (fds[0], fds[1])
}

func temporaryLocation() -> AgentSocketLocation {
    // Short: a Unix socket's path holds at most 103 bytes.
    let base = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "vhw-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return AgentSocketLocation(directory: base.appending(path: "ai", directoryHint: .isDirectory))
}

func cleanUp(_ location: AgentSocketLocation) {
    try? FileManager.default.removeItem(at: location.directory.deletingLastPathComponent())
}

/// Sends `bytes` raw from the client end of a pair, then reads one answer (nil: the server closed without one).
func exchange(_ server: AgentServer, raw bytes: Data) async -> AgentAnswer? {
    let (a, b) = socketPair()
    let serving = Task { await server.serve(a) }
    defer { close(b) }
    let deadline = ContinuousClock.now + .seconds(10)
    try? AgentSocket.writeAll(b, bytes, until: deadline)
    let body = try? AgentSocket.readFrame(b, until: deadline)
    await serving.value
    return body.flatMap { try? AgentFrame.decode(AgentAnswer.self, from: $0) }
}

func frame(_ request: AgentRequest) -> Data { try! AgentFrame.encode(request) }

/// Worth: catches the wire accepting what it must refuse (an unverified peer, an oversize or malformed frame, another
/// version, more requests than allowed, a handler past its time) or the socket's place being anything but this user's
/// alone. Over socket pairs and sockets in temporary folders; peers are checked by injected checks, the real code
/// signature check is the signed build's to prove.
@Suite struct WireTests {
    let echo: AgentServer.Handler = { request in AgentAnswer(result: ["echo": .string(request.name ?? "")]) }

    @Test func aRequestIsAnsweredOnce() async throws {
        let server = AgentServer(location: nil, peerCheck: Accept(), handler: echo)
        let answer = try #require(await exchange(server, raw: frame(AgentRequest(client: .codex, method: .call, name: "fs_list"))))
        #expect(answer.result == ["echo": "fs_list"])
        #expect(answer.refused == nil)
    }

    @Test func anUnverifiedPeerGetsNothingAtAll() async throws {
        let calls = Mutex(0)
        let server = AgentServer(location: nil, peerCheck: Refuse()) { _ in
            calls.withLock { $0 += 1 }
            return AgentAnswer(tools: [])
        }
        #expect(await exchange(server, raw: frame(AgentRequest(client: .codex, method: .list))) == nil)
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func oversizeMalformedAndOtherVersionsAreTurnedAway() async throws {
        let server = AgentServer(location: nil, peerCheck: Accept(), handler: echo)
        var header = Data([0xFF, 0xFF, 0xFF, 0xFF])
        header.append(contentsOf: [0x7B])
        #expect(await exchange(server, raw: header)?.reason == .malformed)
        #expect(throws: AgentWireError.tooLarge) { try AgentFrame.length(header: Data([0x01, 0x00, 0x00, 0x00])) }

        var junk = Data([0, 0, 0, 3])
        junk.append(contentsOf: Array("{x}".utf8))
        #expect(await exchange(server, raw: junk)?.reason == .malformed)

        var request = AgentRequest(client: .codex, method: .list)
        request.v = 2
        #expect(await exchange(server, raw: frame(request))?.reason == .version)
    }

    @Test func aHandlerPastItsTimeIsAbandonedInWords() async throws {
        var limits = AgentServer.Limits()
        limits.handlerTimeout = .seconds(1)
        let cancellable = AgentServer(location: nil, peerCheck: Accept(), limits: limits, clock: ImmediateClock()) { _ in
            let stream = AsyncStream<Void> { _ in }
            for await _ in stream {}
            return AgentAnswer(tools: [])
        }
        let answer = await cancellable.answer(AgentRequest(client: .codex, method: .list))
        #expect(answer.reason == .timedOut)
    }

    @Test func moreRequestsThanAllowedAreToldBusy() async throws {
        var limits = AgentServer.Limits()
        limits.connections = 1
        let (gate, release) = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let server = AgentServer(location: nil, peerCheck: Accept(), limits: limits) { _ in
            started.continuation.yield()
            for await _ in gate { break }
            return AgentAnswer(tools: [])
        }
        let first = Task { await exchange(server, raw: frame(AgentRequest(client: .codex, method: .list))) }
        for await _ in started.stream { break }
        #expect(server.openConnections == 1)
        let second = await exchange(server, raw: frame(AgentRequest(client: .codex, method: .list)))
        #expect(second?.reason == .busy)
        release.yield()
        #expect(await first.value?.tools == [])
    }

    @Test func overARealSocketWithChecksOnBothSides() async throws {
        let location = temporaryLocation()
        defer { cleanUp(location) }
        let server = AgentServer(location: location, peerCheck: Accept(), handler: echo)
        try server.start()
        defer { server.stop() }

        // The folder is this user's alone and the socket 0600.
        var st = stat()
        #expect(lstat(location.directory.path(percentEncoded: false), &st) == 0)
        #expect(st.st_mode & 0o777 == 0o700)
        #expect(lstat(location.socketPath, &st) == 0)
        #expect(st.st_mode & 0o777 == 0o600)

        let client = AppSocketClient(location: location, peerCheck: Accept(), timeout: .seconds(10))
        let answer = try await client.send(AgentRequest(client: .claudeCode, method: .call, name: "fs_read"))
        #expect(answer.result == ["echo": "fs_read"])

        // A bridge that doesn't recognize what answers sends nothing.
        let wary = AppSocketClient(location: location, peerCheck: Refuse(), timeout: .seconds(10))
        await #expect(throws: AgentWireError.peerRefused("not ours")) {
            try await wary.send(AgentRequest(client: .claudeCode, method: .list))
        }
    }

    /// SIGPIPE would end the whole process, so this fails by ending the test run.
    @Test func writingToAPeerThatIsGoneIsAnErrorLikeAnyOther() {
        let (a, b) = socketPair()
        defer { close(a) }
        close(b)
        #expect(throws: AgentWireError.closed) { try AgentSocket.writeAll(a, Data([1]), until: .now + .seconds(5)) }
    }

    /// An AI app can quit at any moment: before it is accepted, while its request is read, and while it is answered.
    @Test func aPeerThatHangsUpAtAnyMomentEndsOnlyItsOwnConnection() async throws {
        let location = temporaryLocation()
        defer { cleanUp(location) }
        var limits = AgentServer.Limits()
        limits.connections = 2  // so that some are told "busy", which is written before anything is read
        let server = AgentServer(location: location, peerCheck: Accept(), limits: limits) { _ in
            AgentAnswer(result: ["text": .string(String(repeating: "x", count: 200_000))])
        }
        try server.start()
        defer { server.stop() }

        let request = frame(AgentRequest(client: .codex, method: .list))
        let deadline = ContinuousClock.now + .seconds(30)
        for round in 0..<200 {
            guard let fd = try? AgentSocket.connect(to: location) else { continue }
            switch round % 4 {
            case 0: break
            case 1: try? AgentSocket.writeAll(fd, request.prefix(3), until: deadline)
            case 2: try? AgentSocket.writeAll(fd, request, until: deadline)
            default:
                try? AgentSocket.writeAll(fd, request, until: deadline)
                usleep(UInt32(round % 40) * 25)
            }
            close(fd)
        }

        // It still answers.
        let client = AppSocketClient(location: location, peerCheck: Accept(), timeout: .seconds(10))
        var answered = false
        for _ in 0..<50 where !answered {
            answered = (try? await client.send(AgentRequest(client: .codex, method: .list)))?.refused == nil
            if !answered { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(answered)
    }

    /// A socket's number is free again once it is closed, and the next listener gets it. A server stopped just as somebody
    /// connects may not go on to take that one's connections.
    @Test func aStoppedServerTakesNoConnectionMeantForTheNext() async throws {
        let first = temporaryLocation(), second = temporaryLocation()
        defer { cleanUp(first); cleanUp(second) }
        let old = AgentServer(location: first, peerCheck: Accept()) { _ in AgentAnswer(result: ["from": "old"]) }
        let new = AgentServer(location: second, peerCheck: Accept()) { _ in AgentAnswer(result: ["from": "new"]) }
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let goOn = DispatchSemaphore(value: 0)
        old.connectionArrived.withLock { $0 = { arrived.yield(); goOn.wait() } }

        try old.start()
        let waiting = try AgentSocket.connect(to: first)
        defer { close(waiting) }
        for await _ in arrivals { break }
        old.stop()
        try new.start()
        defer { new.stop() }
        goOn.signal()
        try await Task.sleep(for: .milliseconds(20))  // the old loop goes on first

        let client = AppSocketClient(location: second, peerCheck: Accept(), timeout: .seconds(10))
        #expect(try await client.send(AgentRequest(client: .codex, method: .list)).result == ["from": "new"])
    }

    @Test func aSquatterOnTheSocketGetsNothingFromTheBridge() async throws {
        let location = temporaryLocation()
        defer { cleanUp(location) }
        let received = Mutex(0)
        // Another program listening where the app would: the bridge's check of the app refuses it before sending.
        let squatter = AgentServer(location: location, peerCheck: Accept()) { _ in
            received.withLock { $0 += 1 }
            return AgentAnswer(tools: [])
        }
        try squatter.start()
        defer { squatter.stop() }
        let bridge = AppSocketClient(location: location, peerCheck: Refuse(), timeout: .seconds(10))
        await #expect(throws: AgentWireError.self) {
            try await bridge.send(AgentRequest(client: .codex, method: .call, name: "fs_write", arguments: ["data": "secret"]))
        }
        #expect(received.withLock { $0 } == 0)
    }

    @Test func nothingListeningIsTheAppNotRunningAndAStaleSocketIsReplaced() async throws {
        let location = temporaryLocation()
        defer { cleanUp(location) }
        let client = AppSocketClient(location: location, peerCheck: Accept(), timeout: .seconds(10))
        await #expect(throws: AgentWireError.appNotRunning) { try await client.send(AgentRequest(client: .codex, method: .list)) }

        // A socket left by an app that quit: nothing answers, so it is replaced.
        try AgentSocket.secureDirectory(location.directory)
        var addr = try AgentSocket.address(location.socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        close(fd)
        await #expect(throws: AgentWireError.appNotRunning) { try await client.send(AgentRequest(client: .codex, method: .list)) }

        let server = AgentServer(location: location, peerCheck: Accept(), handler: echo)
        try server.start()
        defer { server.stop() }
        #expect(try await client.send(AgentRequest(client: .codex, method: .call, name: "x")).result == ["echo": "x"])

        // A second app instance doesn't take over a socket that is being served.
        let second = AgentServer(location: location, peerCheck: Accept(), handler: echo)
        #expect(throws: AgentWireError.self) { try second.start() }
    }

    @Test func aFolderOthersCanEnterIsRefusedByTheBridge() async throws {
        let location = temporaryLocation()
        defer { cleanUp(location) }
        let server = AgentServer(location: location, peerCheck: Accept(), handler: echo)
        try server.start()
        defer { server.stop() }
        chmod(location.directory.path(percentEncoded: false), 0o755)
        let client = AppSocketClient(location: location, peerCheck: Accept(), timeout: .seconds(10))
        await #expect(throws: AgentWireError.unsafeDirectory("not this user's alone")) {
            try await client.send(AgentRequest(client: .codex, method: .list))
        }
    }

    @Test func aPathTooLongForASocketIsSaid() throws {
        let long = "/tmp/" + String(repeating: "x", count: 120)
        #expect(throws: AgentWireError.pathTooLong) { try AgentSocket.address(long) }
    }

    @Test func theRealCheckRefusesAnotherUserAndAnUnsignedBuildDependsOnDebug() {
        let check = CodeSignaturePeerCheck(identifier: CodeSignaturePeerCheck.bridgeIdentifier, team: "ABCDE12345", user: 501)
        #expect(check.refusal(AgentPeer(uid: 502, auditToken: Data(count: 32))) == "another user's process")
        #expect(check.requirement == "identifier \"sh.vaulthalla.app.mcp\" and anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"")
        // A token naming no process: refused.
        #expect(check.refusal(AgentPeer(uid: 501, auditToken: Data(count: 32))) != nil)
        // A team that could bend the requirement is never used.
        #expect(CodeSignaturePeerCheck(identifier: "x", team: "AB\" or 1", user: 501).requirement == nil)
        let unsigned = CodeSignaturePeerCheck(identifier: CodeSignaturePeerCheck.bridgeIdentifier, team: nil, user: 501)
        #expect(!unsigned.isEnforcing)
        #if DEBUG
        #expect(unsigned.refusal(AgentPeer(uid: 501, auditToken: Data(count: 32))) == nil)
        #else
        #expect(unsigned.refusal(AgentPeer(uid: 501, auditToken: Data(count: 32))) != nil)
        #endif
        #expect(unsigned.refusal(AgentPeer(uid: 0, auditToken: Data(count: 32))) == "another user's process")
    }

    @Test func theHintListsOnlyWhatTheAppWrote() throws {
        let location = temporaryLocation()
        defer { cleanUp(location) }
        #expect(AgentAccessHint.read(in: location).isEmpty)
        try AgentAccessHint.write(["codex", "claude-code"], in: location)
        #expect(AgentAccessHint.read(in: location) == ["codex", "claude-code"])
    }
}
