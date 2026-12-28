import Foundation
import Synchronization
import VHCore
@testable import VHTransport

/// The device listener's HTTP routes in memory, behind the lanes' own URLSessions as a local `URLProtocol`: the
/// clients' real request building, delegates, file writing and error mapping, with no socket and no TLS (the trust
/// path is `LaneTrustTests`' integration test). Requests go to `handler` (``HTTPTestServer``'s request and answer
/// types) and are recorded. `dropInsteadOfAnswering` drops the connection at once, `staysSilent` ends the request as one
/// whose time ran out, without waiting for it, and any `delay` holds the answer until the request is cancelled. A drop mid-body (`truncateAfter`) can't be shown this way: URLSession discards the
/// bytes a URLProtocol delivered when it then fails, so that case is `VaultLanesTests`' integration test.
final class MemoryNode: Sendable {
    typealias Request = HTTPTestServer.Request
    typealias Response = HTTPTestServer.Response

    /// The port a node's URLs carry: how the protocol finds the node.
    let port: UInt16
    let handler: HTTPTestServer.Handler
    /// Every request fails with this before an answer (a refused TLS handshake, say), after being recorded.
    let failure: URLError?
    private let state = Mutex(State())

    private struct State {
        var requests: [Request] = []
        var waiter: (count: Int, continuation: CheckedContinuation<Bool, Never>)?
    }

    private static let nodes = Mutex<[UInt16: MemoryNode]>([:])
    private static let ports = Mutex<UInt16>(20_000)

    private init(port: UInt16, failure: URLError?, handler: @escaping HTTPTestServer.Handler) {
        self.port = port
        self.failure = failure
        self.handler = handler
    }

    static func start(failing failure: URLError? = nil,
                      _ handler: @escaping HTTPTestServer.Handler = { _ in .init(status: 200) }) -> MemoryNode {
        let port = ports.withLock { next in
            defer { next = next == 60_000 ? 20_000 : next + 1 }
            return next
        }
        let node = MemoryNode(port: port, failure: failure, handler: handler)
        nodes.withLock { $0[port] = node }
        return node
    }

    static func node(for url: URL?) -> MemoryNode? {
        guard let port = url?.port else { return nil }
        return nodes.withLock { $0[UInt16(port)] }
    }

    func stop() { _ = Self.nodes.withLock { $0.removeValue(forKey: port) } }

    var requests: [Request] { state.withLock { $0.requests } }

    /// The configuration for this node: the test identity and pin (never used: no TLS here).
    func configuration(timeout: Duration = .seconds(5)) throws -> DeviceHTTPClient.Configuration {
        DeviceHTTPClient.Configuration(
            endpoint: NodeEndpoint(host: "127.0.0.1", port: port),
            identity: try WsClientTLSTests.identity(WsClientTLSTests.clientP12),
            serverSPKIPin: WsClientTLSTests.data(hex: WsClientTLSTests.serverSPKI), timeout: timeout)
    }

    func transfers(timeout: Duration = .seconds(5)) throws -> DeviceTransferClient {
        try DeviceTransferClient(configuration: configuration(timeout: timeout), protocolClasses: [MemoryNodeProtocol.self])
    }

    func http(timeout: Duration = .seconds(5)) throws -> DeviceHTTPClient {
        try DeviceHTTPClient(configuration: configuration(timeout: timeout), protocolClasses: [MemoryNodeProtocol.self])
    }

    func record(_ request: Request) {
        let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            state.requests.append(request)
            guard let waiter = state.waiter, state.requests.count >= waiter.count else { return nil }
            state.waiter = nil
            return waiter.continuation
        }
        waiter?.resume(returning: true)
    }

    /// Returns once `count` requests have arrived (handed over as the last one does); false if they don't before the
    /// failsafe, so a client that never asks fails the test instead of hanging it.
    func received(_ count: Int, failsafe: Duration = .seconds(5)) async -> Bool {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if state.requests.count >= count { return true }
                state.waiter = (count, continuation)
                return false
            }
            if ready { return continuation.resume(returning: true) }
            Task {
                try? await Task.sleep(for: failsafe)
                let expired = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                    guard let waiter = state.waiter, waiter.count == count else { return nil }
                    state.waiter = nil
                    return waiter.continuation
                }
                expired?.resume(returning: false)
            }
        }
    }
}

final class MemoryNodeProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canInit(with task: URLSessionTask) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let node = MemoryNode.node(for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        let query = url.query(percentEncoded: true).map { "?" + $0 } ?? ""
        let received = MemoryNode.Request(method: request.httpMethod ?? "GET", target: url.path(percentEncoded: true) + query,
                                          headers: headers, body: Self.body(of: request))
        node.record(received)
        if let failure = node.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        let response = node.handler(received)
        if response.delay != nil { return }  // held until the request is cancelled (stopLoading)
        if response.staysSilent {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        if response.dropInsteadOfAnswering {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        var fields = response.headers
        fields["Content-Length"] = String(response.body.count)
        let head = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: fields)!
        client?.urlProtocol(self, didReceive: head, cacheStoragePolicy: .notAllowed)
        precondition(response.truncateAfter == nil, "a drop mid-body needs a real connection (see the type's note)")
        if !response.body.isEmpty { client?.urlProtocol(self, didLoad: Data(response.body)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { lock.withLock { stopped = true } }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            out.append(buffer, count: n)
        }
        return out
    }
}
