import Foundation
import VHCore
@testable import VHOnePassword

/// An in-memory `vaulthalla-1password`: it speaks the helper's JSON lines (Helpers/vaulthalla-1password/internal/
/// backup/server.go) through `HelperConnection`, so `OnePasswordHelper` runs its real framing, routing, restart,
/// crash-loop and timeout code with no process, no Go and no wall time. What the helper itself decides (item layout,
/// version rules, key checks, refusal hints) is covered by the helper's own `go test`; here each test answers the ops
/// it needs with `on(_:_:)` and inspects the request lines the client wrote.
///
/// Mirrored from the Go helper (and its fake build, fake_on.go), because the client depends on them:
/// - one response line per request, `{"id":<echoed>,"ok":true,"result":…}` or `"ok":false,"error":{…}`;
/// - a line it can't parse is answered with `"id": null` and `bad_request`;
/// - a process serves one account: `account.check` binds it and refuses another with `account_switch`; other ops
///   refuse with `no_session` until an account is checked; an op nobody handles is `unknown_op`;
/// - fault injection, without a session: `fake.crash {code}` exits with that status (default 70) without answering;
///   `fake.sleep {ms}` lets `ms` of clock time pass, then answers `{"slept_ms": ms}` (keep `ms` below the request's
///   timeout); `fake.hang {ms}` lets `ms` pass and never answers; `fake.hold` stays unanswered until
///   `releaseHeld()`; `fake.noise` writes lines nobody can route before its answer.
final class FakeHelperHost: @unchecked Sendable {
    typealias Responder = @Sendable (FakeRequest) -> FakeReply

    let clock = TestClock()
    private let lock = NSLock()
    private var launched: [FakeConnection] = []
    private var responders: [String: Responder] = [:]

    /// Answers `op` (after the session check) with `responder`.
    func on(_ op: String, _ responder: @escaping Responder) {
        lock.withLock { responders[op] = responder }
    }

    func responder(for op: String) -> Responder? {
        lock.withLock { responders[op] }
    }

    /// Every helper the client launched, oldest first.
    var connections: [FakeConnection] { lock.withLock { launched } }

    /// Every request line of `op`, across all launches.
    func requests(_ op: String) -> [FakeRequest] {
        connections.flatMap(\.requests).filter { $0.op == op }
    }

    var launcher: HelperLauncher {
        { [self] _, environment, _ in
            let connection = FakeConnection(host: self, environment: environment)
            lock.withLock { launched.append(connection) }
            return connection
        }
    }

    func client(requestTimeout: Duration = .seconds(120), maxConsecutiveCrashes: Int = 3) -> OnePasswordHelper {
        OnePasswordHelper(
            configuration: .init(
                executableURL: URL(filePath: "/fake/vaulthalla-1password"), environment: ["VH_OP_FAKE": "1"],
                requestTimeout: requestTimeout, maxConsecutiveCrashes: maxConsecutiveCrashes
            ),
            launcher: launcher, clock: clock
        )
    }
}

/// What the fake does with one request.
enum FakeReply: Sendable {
    /// `{"id":…,"ok":true,"result":<json>}`.
    case result(String)
    /// `{"id":…,"ok":false,"error":{…}}`.
    case refuse(code: String, message: String, hint: String? = nil, detail: String? = nil)
    /// `{"id":<echoed>,` followed by this text: envelopes the helper should never send.
    case envelope(String)
    /// Raw lines, written as they are, then `then`.
    indirect case lines([String], then: FakeReply)
    /// A line longer than the client's limit (what HelperProcess reports as `.oversize`).
    case oversize
    /// The helper exits with this status without answering.
    case crash(status: Int32)
    /// `duration` of clock time passes, then `reply`.
    indirect case after(Duration, FakeReply)
    /// `duration` of clock time passes; no answer, ever.
    case hang(Duration)
    /// No answer until `FakeConnection.releaseHeld()`, which answers `{}`.
    case hold
}

/// One request line as the fake received it.
struct FakeRequest: Sendable {
    /// The line without its newline.
    let line: Data

    var text: String { String(decoding: line, as: UTF8.self) }
    var object: [String: Any]? { try? JSONSerialization.jsonObject(with: line) as? [String: Any] }
    var op: String? { object?["op"] as? String }
    var params: [String: Any] { object?["params"] as? [String: Any] ?? [:] }

    /// The id as the helper echoes it (a number or a short string), nil when there is none it would accept.
    var echoedID: String? {
        guard let id = object?["id"] else { return nil }
        if let n = jsonInt(id) { return String(n) }
        if let s = id as? String { return "\"\(s)\"" }
        return nil
    }
}

/// An integer, not a JSON boolean (JSONSerialization hands both back as NSNumber).
func jsonInt(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number.intValue
}

/// A JSON boolean, not a number.
func jsonBool(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

/// One launched fake helper.
final class FakeConnection: HelperConnection, @unchecked Sendable {
    let output: AsyncStream<HelperOutput>
    /// The environment the client launched it with.
    let environment: [String: String]

    private let continuation: AsyncStream<HelperOutput>.Continuation
    private weak var host: FakeHelperHost?
    private let lock = NSLock()
    private var partial = Data()
    private var received: [FakeRequest] = []
    private var status: Int32?
    private var killed = false
    private var boundAccount: String?
    private var held: [String] = [] // echoed ids of `.hold` requests
    private var hung = 0
    private var overlapping = 0

    init(host: FakeHelperHost, environment: [String: String]) {
        self.host = host
        self.environment = environment
        (output, continuation) = AsyncStream.makeStream(of: HelperOutput.self, bufferingPolicy: .unbounded)
    }

    var exitStatus: Int32? { lock.withLock { status } }
    var diagnostics: [String] { [] }

    var requests: [FakeRequest] { lock.withLock { received } }
    var ops: [String] { requests.map { $0.op ?? "?" } }
    /// The accounts `account.check` was sent for, in order.
    var accounts: [String] { requests.filter { $0.op == "account.check" }.map { $0.params["account"] as? String ?? "?" } }
    /// The client terminated it while it was running (as opposed to it exiting by itself).
    var wasTerminated: Bool { lock.withLock { killed } }
    var heldCount: Int { lock.withLock { held.count } }
    /// Requests written while an earlier one was still unanswered (the client sends one at a time).
    var overlaps: Int { lock.withLock { overlapping } }

    func write(_ bytes: UnsafeRawBufferPointer) throws(OnePasswordHelperError) {
        enum Gate { case open([Data]), terminated, exited(Int32) }
        let gate: Gate = lock.withLock {
            if killed { return .terminated } // HelperProcess: stdin closed
            if let status { return .exited(status) } // HelperProcess: EPIPE
            partial.append(contentsOf: bytes)
            var complete: [Data] = []
            while let newline = partial.firstIndex(of: UInt8(ascii: "\n")) {
                complete.append(Data(partial[partial.startIndex..<newline]))
                partial.removeSubrange(partial.startIndex...newline)
            }
            return .open(complete)
        }
        switch gate {
        case .terminated: throw .closed
        case .exited(let status): throw .exited(status: status)
        case .open(let lines): for line in lines { handle(FakeRequest(line: line)) }
        }
    }

    func terminate() {
        let finish = lock.withLock {
            guard status == nil else { return false }
            killed = true
            status = SIGTERM
            return true
        }
        if finish { continuation.finish() }
    }

    /// Answers the oldest held request with `{}`.
    func releaseHeld() {
        let id: String? = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
        if let id { emit(#"{"id":\#(id),"ok":true,"result":{}}"#) }
    }

    // MARK: - The helper's side

    private func handle(_ request: FakeRequest) {
        lock.withLock {
            if !held.isEmpty || hung > 0 { overlapping += 1 }
            received.append(request)
        }
        guard let object = request.object, let op = object["op"] as? String, let id = request.echoedID else {
            emit(#"{"id":null,"ok":false,"error":{"code":"bad_request","message":"malformed request: malformed JSON"}}"#)
            return
        }
        perform(reply(to: request, op: op), id: id)
    }

    private func reply(to request: FakeRequest, op: String) -> FakeReply {
        switch op {
        case "fake.crash":
            return .crash(status: Int32(jsonInt(request.params["code"]) ?? 70))
        case "fake.sleep":
            let ms = jsonInt(request.params["ms"]) ?? 0
            return .after(.milliseconds(ms), .result(#"{"slept_ms":\#(ms)}"#))
        case "fake.hang":
            return .hang(.milliseconds(jsonInt(request.params["ms"]) ?? 0))
        case "fake.hold":
            return .hold
        case "fake.noise":
            return .lines(
                [#"{"id":"noise-1","ok":true,"result":{}}"#, "not json at all", #"{"id":999999,"ok":true,"result":{}}"#],
                then: .result(#"{"noisy":true}"#))
        case "account.check":
            let account = request.params["account"] as? String ?? ""
            let refused: Bool = lock.withLock {
                if let bound = boundAccount, bound != account { return true }
                boundAccount = account
                return false
            }
            if refused {
                return .refuse(code: "account_switch", message: "this helper process is bound to another 1Password account")
            }
            return .result(#"{"account":\#(Self.quoted(account)),"connected":true,"vault_count":1}"#)
        default:
            if lock.withLock({ boundAccount == nil }) {
                return .refuse(code: "no_session", message: "run account.check first")
            }
            guard let responder = host?.responder(for: op) else { return .refuse(code: "unknown_op", message: "unknown op") }
            return responder(request)
        }
    }

    private func perform(_ reply: FakeReply, id: String) {
        switch reply {
        case .result(let json):
            emit(#"{"id":\#(id),"ok":true,"result":\#(json)}"#)
        case .refuse(let code, let message, let hint, let detail):
            var error = #"{"code":\#(Self.quoted(code)),"message":\#(Self.quoted(message))"#
            if let hint { error += #","hint":\#(Self.quoted(hint))"# }
            if let detail { error += #","detail":\#(Self.quoted(detail))"# }
            emit(#"{"id":\#(id),"ok":false,"error":\#(error)}}"#)
        case .envelope(let rest):
            emit(#"{"id":\#(id),"# + rest)
        case .lines(let lines, let then):
            for line in lines { emit(line) }
            perform(then, id: id)
        case .oversize:
            continuation.yield(.oversize)
        case .crash(let code):
            let finish = lock.withLock {
                guard status == nil else { return false }
                status = code
                return true
            }
            if finish { continuation.finish() }
        case .after(let duration, let then):
            host?.clock.advance(by: duration)
            perform(then, id: id)
        case .hang(let duration):
            lock.withLock { hung += 1 }
            host?.clock.advance(by: duration)
        case .hold:
            lock.withLock { held.append(id) }
        }
    }

    private func emit(_ line: String) {
        continuation.yield(.line(Array(line.utf8)))
    }

    private static func quoted(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }
}

/// A hand-off for something another task does next (the client writing a request, releasing its helper), for the
/// few places a test can't await it directly: yields at most `limit` times, never waits on time.
func eventually(limit: Int = 1000, _ condition: () -> Bool) async -> Bool {
    for _ in 0..<limit {
        if condition() { return true }
        await Task.yield()
    }
    return condition()
}
