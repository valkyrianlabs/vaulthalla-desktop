import Foundation
import Network
import Security
import Synchronization
import Testing
import VHContract
import VHCore
import VHIdentity
@testable import VHMCP
import VHNodes
@testable import VHTransport

/// The one check of the bridge's credentials that needs the real boundary: the TLS stack (`DeviceHTTPClient`'s SPKI
/// pinning, a client certificate the server requires) and the Keychain (``KeychainNodeConnector`` reading the
/// device key). Everything else about credentials is in `CredentialTests`, on fakes.
///
/// Keychain hygiene as in `Tests/VHIdentityTests/TestSupport.swift`: the file keychain, a namespace unique to the run,
/// only the tags below, everything deleted afterwards (also on failure), and the keychain lock shared with the other
/// targets that write keys. Every wait is bounded: the suite's time limit, the listener's start, the lock, and the
/// bridge's own timeouts.
@Suite(.serialized, .enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"), .timeLimit(.minutes(1)))
struct IntegrationTLSTests {
    static let tags = ["node-a", "server-a"]

    /// Worth: only real TLS shows the pinned server key refusing another server before anything is sent, and the
    /// node's own device key from the Keychain presented as the client certificate.
    @Test func theRealTLSStackPinsTheServerAndPresentsTheDeviceKey() async throws {
        try await withKeychain { store in
            let keys = DeviceKeys(primary: store, development: nil)
            let device = try await store.createIdentity(for: "node-a", deviceName: "Test Mac", backend: .software)
            let server = try await store.createIdentity(for: "server-a", deviceName: "Server A", backend: .software)
            let daemon = FakeDaemon(name: "alpha", tools: Catalog.standard)
            let listener = try await MCPListener.start(identity: server, device: device.spkiSHA256, daemon: daemon)
            defer { listener.stop() }

            let registry = TempRegistry()
            defer { registry.remove() }
            var node = TempRegistry.paired("node-a", name: "Alpha", port: listener.port, pin: server.spkiSHA256,
                                           deviceID: device.deviceID)
            try registry.writer.add(node)
            // Real TLS: the first request selects the endpoint and handshakes, which takes seconds on a slow runner, so
            // the answers get 40 s (within the suite's minute) instead of the in-memory tests' 5 s safety net.
            var settings = Client.settings(deadline: .seconds(10))
            settings.listTimeout = .seconds(10)

            // The pinned server: answered, with this Mac's key for the node as the client certificate.
            let client = Client(registry: registry.store,
                                connector: KeychainNodeConnector(keys: keys, registry: registry.store), settings: settings,
                                waitLimit: .seconds(40))
            let ran = try await client.call("vh_read", ["node": "Alpha", "command": "vault list"])
            #expect(ran["result"]?.text == "alpha ran vh_read")
            #expect(!listener.clientSPKIs.isEmpty && listener.clientSPKIs.allSatisfy { $0 == device.spkiSHA256 })
            for request in listener.requests {
                #expect(request.method == "POST" && request.target == "/mcp")
                #expect(request.header("Origin") == nil)
                #expect(request.header("Content-Type") == "application/json")
            }
            await client.bridge.shutdown()

            // The same server under another pin: never trusted, and nothing is sent to it.
            let sent = listener.requests.count
            node.pairing = .paired(serverSPKISHA256: Data(repeating: 9, count: 32), deviceID: device.deviceID, since: .now)
            try registry.writer.update(node)
            let wary = Client(registry: registry.store,
                              connector: KeychainNodeConnector(keys: keys, registry: registry.store), settings: settings,
                              waitLimit: .seconds(40))
            #expect(JSONValue.array(try await wary.tools()).toolNames == ["nodes_list"])
            let row = try #require(try await wary.nodeRows().first)
            #expect(row["reachable"] == false)
            #expect(row["problem"]?.stringValue?.contains("doesn't match") == true)
            #expect(listener.requests.count == sent, "nothing was sent to a server with another key")
            await wary.bridge.shutdown()
        }
    }

    private func withKeychain(_ body: (DeviceIdentityStore) async throws -> Void) async throws {
        try await KeychainLock.withLock {
            let store = DeviceIdentityStore(configuration: .init(
                namespace: "sh.vaulthalla.app.test.\(UUID().uuidString.lowercased())", keychain: .fileBased))
            do {
                try await body(store)
            } catch {
                await cleanUp(store)
                throw error
            }
            await cleanUp(store)
        }
    }

    private func cleanUp(_ store: DeviceIdentityStore) async {
        for tag in Self.tags { try? await store.deleteIdentity(for: tag) }
    }
}

/// The keychain lock every test target that writes keys takes (see VHIdentityTests): the file keychain fails under
/// concurrent writers, and `swift test` runs all targets in one process. Gives up after 30 s instead of waiting
/// forever.
enum KeychainLock {
    static func withLock(_ body: () async throws -> Void) async throws {
        let file = open(FileManager.default.temporaryDirectory.appending(path: "sh.vaulthalla.app.test.keychain.lock").path,
                        O_CREAT | O_RDWR, 0o600)
        guard file >= 0 else { throw TestFailure("the keychain lock file can't be opened") }
        defer { close(file) }
        var attempts = 0
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            attempts += 1
            guard attempts < 3000 else { throw TestFailure("the keychain lock stayed taken for 30 s") }
            try await Task.sleep(for: .milliseconds(10))
        }
        defer { flock(file, LOCK_UN) }
        try await body()
    }
}

/// `/mcp` on 127.0.0.1 over TLS 1.3 with a required client certificate (integration only), answering through a ``FakeDaemon`` the way
/// the daemon's device listener does: only the paired device's key gets an answer (anything else: 403), only POST,
/// no `Origin`, JSON content type. HTTP/1.1 with keep-alive, as URLSession expects.
final class MCPListener: Sendable {
    struct Request: Sendable {
        var method: String
        var target: String
        var headers: [String: String]
        var body: Data
        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "vh.test.mcp-listener")
    private let daemon: FakeDaemon
    /// The one device key the node accepts (nil: none, every key is revoked).
    private let device: Mutex<Data?>
    private let connections = Mutex<[ObjectIdentifier: (NWConnection, Data?)]>([:])
    private let received = Mutex<[Request]>([])
    private let peers = Mutex<[Data]>([])

    static func start(identity: DeviceIdentity, device: Data, daemon: FakeDaemon) async throws -> MCPListener {
        let listener = try MCPListener(identity: identity, device: device, daemon: daemon)
        try await listener.ready()
        return listener
    }

    private init(identity: DeviceIdentity, device: Data, daemon: FakeDaemon) throws {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_local_identity(security, sec_identity_create(identity.secIdentity)!)
        sec_protocol_options_set_peer_authentication_required(security, true)
        // Like the daemon: accept any certificate at the handshake, authorize by SPKI afterwards.
        sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.daemon = daemon
        self.device = Mutex(device)
    }

    /// The device row's key changes (a rotation the owner made), or is revoked (nil).
    func accept(_ spki: Data?) {
        device.withLock { $0 = spki }
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var requests: [Request] { received.withLock { $0 } }
    var clientSPKIs: [Data] { peers.withLock { $0 } }

    func stop() {
        for (connection, _) in connections.withLock({ $0.values }) { connection.cancel() }
        listener.cancel()
    }

    private func ready() async throws {
        let once = Mutex(false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                let result: Result<Void, any Error>? = switch state {
                case .ready: .success(())
                case .failed(let error): .failure(error)
                default: nil
                }
                guard let result, once.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(with: result)
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
            // Bounded: a listener that never becomes ready fails the test in seconds.
            queue.asyncAfter(deadline: .now() + 10) {
                guard once.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(throwing: TestFailure("the TLS listener didn't start within 10 s"))
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        connections.withLock { $0[ObjectIdentifier(connection)] = (connection, nil) }
        connection.stateUpdateHandler = { [weak self] state in
            guard case .ready = state, let self else { return }
            let spki = Self.peerSPKI(connection)
            if let spki { peers.withLock { $0.append(spki) } }
            connections.withLock { $0[ObjectIdentifier(connection)] = (connection, spki) }
            read(connection, buffer: Data())
        }
        connection.start(queue: queue)
    }

    private static func peerSPKI(_ connection: NWConnection) -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return nil }
        var leaf: SecCertificate?
        sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
            if leaf == nil { leaf = sec_certificate_copy_ref(certificate).takeRetainedValue() }
        }
        return leaf.flatMap(CertificateSPKI.sha256(of:))
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        if let (request, rest) = Self.parse(buffer) {
            received.withLock { $0.append(request) }
            let spki = connections.withLock { $0[ObjectIdentifier(connection)]?.1 }
            let (status, body) = answer(request, from: spki)
            connection.send(content: Self.encode(status: status, body: body), completion: .contentProcessed { _ in })
            return read(connection, buffer: rest)
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, done, error in
            guard let self, error == nil else { return connection.cancel() }
            var next = buffer
            if let content { next.append(content) }
            if done && content == nil { return connection.cancel() }
            read(connection, buffer: next)
        }
    }

    private func answer(_ request: Request, from spki: Data?) -> (Int, Data) {
        guard let spki, spki == device.withLock({ $0 }) else { return (403, Data(#"{"error":"device_unknown"}"#.utf8)) }
        guard request.target == "/mcp" else { return (404, Data()) }
        guard request.header("Origin") == nil else { return (403, Data(#"{"error":"Origin not allowed"}"#.utf8)) }
        guard request.method == "POST" else { return (405, Data()) }
        guard request.header("Content-Type")?.contains("application/json") == true,
              let message = try? JSONDecoder().decode(JSONValue.self, from: request.body)
        else { return (400, Data()) }
        let (status, body) = daemon.respond(message, protocolVersion: request.header("MCP-Protocol-Version"))
        return (status, body.map { try! JSONEncoder().encode($0) } ?? Data())
    }

    private static func parse(_ buffer: Data) -> (Request, Data)? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard buffer.distance(from: end.upperBound, to: buffer.endIndex) >= length else { return nil }
        let bodyEnd = buffer.index(end.upperBound, offsetBy: length)
        let request = Request(method: String(start[0]), target: String(start[1]), headers: headers,
                              body: Data(buffer[end.upperBound..<bodyEnd]))
        return (request, Data(buffer[bodyEnd...]))
    }

    private static func encode(status: Int, body: Data) -> Data {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
                      405: "Method Not Allowed"][status] ?? "Status"
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(body.count)\r\n"
        if !body.isEmpty { head += "Content-Type: application/json\r\n" }
        head += "\r\n"
        return Data(head.utf8) + body
    }
}
