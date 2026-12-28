import Foundation
import Darwin
import Synchronization

/// The app's side of the wire: listens at ``AgentSocketLocation``, accepts only peers ``PeerCheck`` accepts (the bridge),
/// reads one request per connection, answers through `handler`, and closes. Bounded everywhere: the number of
/// connections at once (more are answered "busy"), a frame's size, the time to read a request and to write an answer,
/// and the time a handler may take (past it the bridge is told, and the handler's task is cancelled).
///
/// A peer that fails the check gets nothing at all: the connection is closed before a byte is read or written. Nothing
/// here logs content: only counts and outcomes, through `log`.
public final class AgentServer: Sendable {
    public struct Limits: Sendable {
        /// Connections served at once; more are told "busy".
        public var connections = 8
        /// How long a peer has to send its request.
        public var readTimeout: Duration = .seconds(10)
        /// How long writing the answer may take.
        public var writeTimeout: Duration = .seconds(30)
        /// How long the handler may take.
        public var handlerTimeout: Duration = .seconds(120)

        public init() {}
    }

    public typealias Handler = @Sendable (AgentRequest) async -> AgentAnswer

    let location: AgentSocketLocation?
    let peerCheck: any PeerCheck
    let limits: Limits
    let handler: Handler
    let clock: any Clock<Duration>
    let log: @Sendable (String) -> Void

    private struct State {
        var listener: Int32 = -1
        var running = false
        var open = 0
    }

    private let state = Mutex(State())
    /// Tests hold the accept loop here: somebody has connected and isn't accepted yet.
    let connectionArrived = Mutex<(@Sendable () -> Void)?>(nil)
    private static let io = DispatchQueue(label: "sh.vaulthalla.agent-wire.io", qos: .userInitiated, attributes: .concurrent)

    public init(location: AgentSocketLocation?, peerCheck: any PeerCheck, limits: Limits = Limits(),
                clock: any Clock<Duration> = ContinuousClock(), log: @escaping @Sendable (String) -> Void = { _ in },
                handler: @escaping Handler) {
        self.location = location
        self.peerCheck = peerCheck
        self.limits = limits
        self.clock = clock
        self.log = log
        self.handler = handler
    }

    /// Connections being served now.
    public var openConnections: Int { state.withLock { $0.open } }

    /// Starts listening (a stale socket is replaced; one another process serves is not).
    public func start() throws(AgentWireError) {
        guard let location else { throw .appNotRunning }
        let fd = try AgentSocket.listen(at: location)
        state.withLock {
            $0.listener = fd
            $0.running = true
        }
        let thread = Thread { [self] in acceptLoop(fd) }
        thread.name = "vaulthalla agent wire"
        thread.start()
        log("listening for AI apps")
    }

    /// Stops listening and removes the socket. Connections being served finish on their own.
    public func stop() {
        let fd: Int32 = state.withLock {
            let fd = $0.listener
            $0.listener = -1
            $0.running = false
            return fd
        }
        guard fd >= 0 else { return }
        if let location { unlink(location.socketPath) }
        log("stopped listening for AI apps")
    }

    /// Accepts until ``stop()``, then closes `listener`. Only the loop closes it: closed under the loop, its number could
    /// already be another socket's when the loop goes on to accept.
    private func acceptLoop(_ listener: Int32) {
        defer { close(listener) }
        func isRunning() -> Bool { state.withLock { $0.running && $0.listener == listener } }
        while isRunning() {
            var p = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let n = poll(&p, 1, 250)
            if n <= 0 { continue }
            connectionArrived.withLock { $0 }?()
            guard isRunning() else { return }
            let fd = accept(listener, nil, nil)
            if fd < 0 { continue }
            Task.detached { [self] in await serve(fd) }
        }
    }

    /// Serves one connected socket and closes it: the peer check, one request, one answer. Tests hand it one end of a
    /// socket pair.
    public func serve(_ fd: Int32) async {
        defer { close(fd) }
        guard let peer = AgentPeer.of(fd) else {
            log("refused a connection: its peer can't be identified")
            return
        }
        if let why = peerCheck.refusal(peer) {
            log("refused a connection: \(why)")
            return
        }
        let admitted = state.withLock { s -> Bool in
            guard s.open < limits.connections else { return false }
            s.open += 1
            return true
        }
        guard admitted else {
            log("busy: refused a request")
            await write(fd, AgentAnswer(refused: "Vaulthalla is busy with other requests from AI apps. Try again in a moment.",
                                        reason: .busy))
            return
        }
        defer { state.withLock { $0.open -= 1 } }

        let body: Data
        do {
            let deadline = ContinuousClock.now + limits.readTimeout
            body = try await Self.run { () throws(AgentWireError) in try AgentSocket.readFrame(fd, until: deadline) }
        } catch .tooLarge {
            log("refused a request: too large")
            await write(fd, AgentAnswer(refused: "The request was larger than Vaulthalla accepts.", reason: .malformed))
            return
        } catch {
            log("a request couldn't be read: \(error)")
            return
        }
        guard let request = try? AgentFrame.decode(AgentRequest.self, from: body) else {
            log("refused a request: malformed")
            await write(fd, AgentAnswer(refused: "The request couldn't be read.", reason: .malformed))
            return
        }
        guard request.v == AgentWire.version else {
            await write(fd, AgentAnswer(refused: "This bridge and Vaulthalla are different versions. Update Vaulthalla and restart the AI app.",
                                        reason: .version))
            return
        }
        await write(fd, await answer(request))
    }

    /// The handler's answer, or "took too long" past the limit (its task is cancelled then).
    func answer(_ request: AgentRequest) async -> AgentAnswer {
        let handler = handler, clock = clock, limit = limits.handlerTimeout
        return await withTaskGroup(of: AgentAnswer?.self) { group in
            group.addTask { await handler(request) }
            group.addTask {
                try? await clock.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if let first { return first }
            log("a request took too long")
            return AgentAnswer(refused: "Vaulthalla took too long to answer, so the request was abandoned. It may still finish: check before trying again.",
                               reason: .timedOut)
        }
    }

    private func write(_ fd: Int32, _ answer: AgentAnswer) async {
        let frame: Data
        do {
            frame = try AgentFrame.encode(answer)
        } catch {
            guard let small = try? AgentFrame.encode(AgentAnswer(refused: "The answer was larger than Vaulthalla sends.",
                                                                 reason: .malformed)) else { return }
            frame = small
        }
        let deadline = ContinuousClock.now + limits.writeTimeout
        do {
            try await Self.run { () throws(AgentWireError) in try AgentSocket.writeAll(fd, frame, until: deadline) }
        } catch {
            log("an answer couldn't be written: \(error)")
        }
    }

    /// Runs blocking socket work off the cooperative pool.
    static func run<T: Sendable>(_ body: @escaping @Sendable () throws(AgentWireError) -> T) async throws(AgentWireError) -> T {
        let result: Result<T, AgentWireError> = await withCheckedContinuation { done in
            io.async {
                do throws(AgentWireError) { done.resume(returning: .success(try body())) } catch {
                    done.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }
}

/// The bridge's side: one request per connection to the running app, after checking that the app is Vaulthalla's own
/// (``PeerCheck``) and that the socket's folder is this user's alone; nothing is sent to anything else. It never
/// launches the app: nothing listening is ``AgentWireError/appNotRunning``.
public struct AppSocketClient: Sendable {
    public let location: AgentSocketLocation
    public let peerCheck: any PeerCheck
    /// How long the whole exchange may take; the app gives up on its own side sooner.
    public var timeout: Duration

    public init(location: AgentSocketLocation, peerCheck: any PeerCheck, timeout: Duration = .seconds(150)) {
        self.location = location
        self.peerCheck = peerCheck
        self.timeout = timeout
    }

    /// The bridge's: this process's socket place, and the app's signature by this team.
    public static func standard() -> AppSocketClient {
        AppSocketClient(location: .current(), peerCheck: CodeSignaturePeerCheck(identifier: CodeSignaturePeerCheck.appIdentifier))
    }

    public func send(_ request: AgentRequest) async throws(AgentWireError) -> AgentAnswer {
        let frame = try AgentFrame.encode(request)
        let location = location, peerCheck = peerCheck
        let deadline = ContinuousClock.now + timeout
        let socket = Mutex<Int32>(-1)
        let result: Result<AgentAnswer, AgentWireError> = await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                AgentServer.runQueue.async {
                    do throws(AgentWireError) {
                        guard FileManager.default.fileExists(atPath: location.socketPath) else { throw .appNotRunning }
                        guard AgentSocket.isPrivateDirectory(location.directory) else {
                            throw .unsafeDirectory("not this user's alone")
                        }
                        let fd = try AgentSocket.connect(to: location)
                        socket.withLock { $0 = fd }
                        defer {
                            socket.withLock { $0 = -1 }
                            close(fd)
                        }
                        guard let peer = AgentPeer.of(fd) else { throw .peerRefused("it can't be identified") }
                        if let why = peerCheck.refusal(peer) { throw .peerRefused(why) }
                        try AgentSocket.writeAll(fd, frame, until: deadline)
                        let body = try AgentSocket.readFrame(fd, until: deadline)
                        done.resume(returning: .success(try AgentFrame.decode(AgentAnswer.self, from: body)))
                    } catch {
                        done.resume(returning: .failure(error))
                    }
                }
            }
        } onCancel: {
            socket.withLock { fd in if fd >= 0 { shutdown(fd, SHUT_RDWR) } }
        }
        return try result.get()
    }
}

extension AgentServer {
    static var runQueue: DispatchQueue { io }
}
