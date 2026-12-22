import Foundation
import Network
import Security
import Synchronization
import Testing
import VHCore
@testable import VHTransport

/// The lanes' trust with App Transport Security relaxed for arbitrary hosts (AppTransportSecurityTests): every
/// URLSession lane still refuses a server whose key isn't pinned, by IP or by host name, and a failed TLS handshake is
/// its own failure (``TransferError/handshake(_:)``), never a dropped connection that is retried, rerouted or resumed.
///
/// ATS itself can't be reproduced here: it applies to bundled apps, and `localhost` and IP literals are exempt from it
/// anyway. The host-name cases show that the pin, not the system's trust or the name, decides; the shipped bundles'
/// ATS dictionary is checked by AppTransportSecurityTests, and only a real build against a node added by host name
/// shows the system honouring it.
///
/// The real TLS is one integration test; the uploader's reaction to a refused handshake or a dropped connection goes
/// through the node in memory.
@Suite struct LaneTrustTests {
    static let pin = WsClientTLSTests.data(hex: WsClientTLSTests.serverSPKI)
    static let wrongPin = Data(repeating: 0xAB, count: 32)

    private static func configuration(host: String, port: UInt16, pin: Data) throws -> DeviceHTTPClient.Configuration {
        DeviceHTTPClient.Configuration(
            endpoint: NodeEndpoint(host: host, port: port),
            identity: try WsClientTLSTests.identity(WsClientTLSTests.clientP12), serverSPKIPin: pin,
            timeout: .seconds(5))
    }

    /// The device server, or one that speaks TLS 1.2 at most: the client's TLS 1.3 floor fails the handshake, as a
    /// refused system trust evaluation does (both are NSURLErrorDomain -1200-class errors).
    private static func server(tls12Only: Bool = false, _ handler: @escaping HTTPTestServer.Handler = { _ in .init(status: 200) })
        async throws -> HTTPTestServer
    {
        guard tls12Only else {
            return try await HTTPTestServer.start(tls: try WsClientTLSTests.serverTLS(clientSPKI: Recorded()), handler: handler)
        }
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_local_identity(
            security, sec_identity_create(try WsClientTLSTests.identity(WsClientTLSTests.serverP12))!)
        return try await HTTPTestServer.start(tls: options, handler: handler)
    }

    private static func file(bytes: Int = 4096) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "vh-trust-\(UUID().uuidString).bin")
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    // MARK: The real trust (integration)

    /// Worth: URLSession's real TLS 1.3 with this Mac's certificate, which no fake can stand in for: both lane clients
    /// (requests and streaming) accept only the pinned key or the announced next one, by IP and by host name, and
    /// send nothing to another; the identity is presented on every new connection; the node's 403, which URLSession
    /// hides behind a client-certificate error, is a typed refusal after which the client still works; and a refused
    /// handshake (a TLS 1.2-only server) is reported as a handshake failure, but a connection closed during the
    /// handshake as a lost one, which rests on a stream error code only the system can supply.
    @Test(.enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"), .timeLimit(.minutes(1)))
    func theLanesTrustOnlyThePinAndPresentThisMac() async throws {
        let blob = Data((0..<64).map { UInt8($0) })
        let handler: HTTPTestServer.Handler = { request in
            if request.target.contains("secret") {
                return .init(status: 403, headers: request.target.contains("closing") ? ["Connection": "close"] : [:],
                             body: Data("device_unknown".utf8))
            }
            return .init(status: 200, headers: ["Connection": "close"], body: blob)
        }
        let clientSPKI = Recorded<String>()
        let server = try await HTTPTestServer.start(tls: try WsClientTLSTests.serverTLS(clientSPKI: clientSPKI),
                                                    handler: handler)
        defer { server.stop() }
        let source = try Self.file()
        defer { try? FileManager.default.removeItem(at: source) }

        for host in ["127.0.0.1", "localhost"] {
            let good = try DeviceHTTPClient(configuration: Self.configuration(host: host, port: server.port, pin: Self.pin))
            defer { good.invalidate() }
            // A new connection each time (the server closes them): the identity is presented every time.
            for _ in 0 ..< 2 {
                clientSPKI.record(nil)
                let (data, response) = try await good.download(vaultID: 1, path: "/a")
                #expect(response.statusCode == 200 && data == blob)
                #expect(clientSPKI.value == WsClientTLSTests.clientSPKI)
            }
            // The 403 URLSession hides, kept or closed: typed, and the client works after it.
            for path in ["/secret", "/secret-closing"] {
                await #expect(throws: DeviceHTTPError.forbidden) { _ = try await good.download(vaultID: 1, path: path) }
                #expect(try await good.download(vaultID: 1, path: "/a").1.statusCode == 200)
            }

            let streaming = try DeviceTransferClient(configuration: Self.configuration(host: host, port: server.port,
                                                                                       pin: Self.pin))
            defer { streaming.invalidate() }
            var request = URLRequest(url: try streaming.http.url(path: "/upload/content"))
            request.httpMethod = "PUT"
            #expect(try await streaming.upload(request, fromFile: source) { _, _ in }.1.statusCode == 200)

            let before = server.requests.count
            let wrong = try DeviceHTTPClient(configuration: Self.configuration(host: host, port: server.port,
                                                                               pin: Self.wrongPin))
            defer { wrong.invalidate() }
            await #expect(throws: DeviceHTTPError.pinMismatch(observedSPKISHA256: Self.pin)) {
                _ = try await wrong.download(vaultID: 1, path: "/a")
            }
            let wrongStreaming = try DeviceTransferClient(configuration: Self.configuration(host: host, port: server.port,
                                                                                            pin: Self.wrongPin))
            defer { wrongStreaming.invalidate() }
            await #expect(throws: TransferError.pinMismatch) {
                _ = try await wrongStreaming.upload(request, fromFile: source) { _, _ in }
            }
            #expect(server.requests.count == before)
        }

        // The announced next key is taken in place of the current one.
        let next = try DeviceHTTPClient(configuration: .init(
            endpoint: NodeEndpoint(host: "127.0.0.1", port: server.port),
            identity: try WsClientTLSTests.identity(WsClientTLSTests.clientP12), serverSPKIPin: Self.wrongPin,
            nextServerSPKIPin: Self.pin, timeout: .seconds(5)))
        defer { next.invalidate() }
        #expect(try await next.download(vaultID: 1, path: "/a").1.statusCode == 200)

        // A server at TLS 1.2 at most: the client's TLS 1.3 floor fails the handshake, reported as such.
        let old = try await Self.server(tls12Only: true)
        defer { old.stop() }
        let http = try DeviceHTTPClient(configuration: Self.configuration(host: "127.0.0.1", port: old.port, pin: Self.pin))
        defer { http.invalidate() }
        await #expect(throws: DeviceHTTPError.handshake(.serverNotVerified)) {
            _ = try await http.download(vaultID: 1, path: "/a")
        }
        #expect(old.requests.isEmpty)

        // A node that goes away before the handshake ends (it is restarting) is a lost connection.
        let closing = try ClosingListener()
        defer { closing.stop() }
        let lost = try DeviceHTTPClient(configuration: Self.configuration(host: "127.0.0.1", port: closing.port, pin: Self.pin))
        defer { lost.invalidate() }
        do {
            _ = try await lost.download(vaultID: 1, path: "/a")
            Issue.record("the request should have failed")
        } catch {
            guard case .transport = error else {
                Issue.record("expected a lost connection, got \(error)")
                return
            }
        }
    }

    // MARK: A failed handshake

    /// Worth: catches a handshake failure classified as a dropped connection (retried, rerouted or resumed).
    @Test func handshakeErrorsAreTheirOwnFailure() {
        let delegate = TrustDelegate(identity: IdentityBox(try! WsClientTLSTests.identity(WsClientTLSTests.clientP12)),
                                     pins: [Self.pin])
        for code: URLError.Code in [.secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                                    .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid] {
            #expect(delegate.classify(URLError(code)) == .handshake(.serverNotVerified))
        }
        // No identity was asked for, so a missing-certificate error is the server refusing this Mac.
        #expect(delegate.classify(URLError(.clientCertificateRejected)) == .handshake(.clientRefused))
        #expect(delegate.classify(URLError(.clientCertificateRequired)) == .handshake(.clientRefused))
        #expect(delegate.classify(URLError(.networkConnectionLost)) == .transport(URLError(.networkConnectionLost).localizedDescription))
        #expect(delegate.classify(URLError(.timedOut)) == .timeout)

        for failure: HandshakeFailure in [.serverNotVerified, .clientRefused] {
            let error = TransferError(DeviceHTTPError.handshake(failure))
            #expect(error == .handshake(failure))
            #expect(!error.isRetryable)
            #expect(!ResumableUploader.reroutable(error))
            #expect(!ResumableUploader.resumable(error))
        }
        #expect(TransferError.handshake(.serverNotVerified).message.contains("couldn't verify the server"))
        #expect(TransferError.handshake(.clientRefused).message.contains("refused this Mac"))
    }

    /// A connection closed during the handshake, as URLSession reports it.
    private static func closed(_ code: OSStatus) -> URLError {
        URLError(.secureConnectionFailed, userInfo: ["_kCFStreamErrorCodeKey": NSNumber(value: code)])
    }

    /// Worth: catches an upload that gives up, and forgets what the node already holds, because the node restarted or
    /// the route dropped while a connection was being set up.
    @Test func aConnectionClosedDuringTheHandshakeIsALostConnection() async throws {
        let delegate = TrustDelegate(identity: IdentityBox(try WsClientTLSTests.identity(WsClientTLSTests.clientP12)),
                                     pins: [Self.pin])
        for code in [errSSLClosedGraceful, errSSLClosedAbort, errSSLClosedNoNotify] {
            guard case .transport = delegate.classify(Self.closed(code)) else {
                Issue.record("\(code) should be a lost connection")
                continue
            }
        }
        #expect(delegate.classify(Self.closed(errSSLPeerHandshakeFail)) == .handshake(.serverNotVerified))

        let server = MemoryNode.start(failing: Self.closed(errSSLClosedNoNotify))
        defer { server.stop() }
        let source = try Self.file()
        defer { try? FileManager.default.removeItem(at: source) }
        let transfers = try server.transfers()
        defer { transfers.invalidate() }
        var policy = ResumableUploader.Policy()
        policy.sessionRetries = 2
        policy.backoff = .zero
        let uploader = ResumableUploader(transfers: transfers, monitor: TransferMonitor(node: "trust-test"), policy: policy)
        let record = ResumableUploader.plan([.init(source: source, relativePath: "a.bin", size: 4096)], vaultID: 1,
                                            into: "/")
        do {
            _ = try await uploader.upload(record)
            Issue.record("the upload should have failed")
        } catch {
            #expect(ResumableUploader.resumable(error))
        }
        #expect(server.requests.count == 3)
    }

    /// The reported bug's second half: the uploader used to wait for another route, back off and retry five times.
    ///
    /// Worth: catches the uploader retrying, rerouting or reporting a wait after a refused handshake (the node, in
    /// memory, refuses every handshake as URLSession reports it).
    @Test func theUploaderGivesUpAtOnceOnAFailedHandshake() async throws {
        let server = MemoryNode.start(failing: URLError(.secureConnectionFailed))
        defer { server.stop() }
        let source = try Self.file()
        defer { try? FileManager.default.removeItem(at: source) }
        let transfers = try server.transfers()
        defer { transfers.invalidate() }
        var uploader = ResumableUploader(transfers: transfers, monitor: TransferMonitor(node: "trust-test"))
        let reroutes = Mutex(0)
        uploader.reroute = {
            reroutes.withLock { $0 += 1 }
            return nil
        }
        let reports = Reports()
        let record = ResumableUploader.plan([.init(source: source, relativePath: "a.bin", size: 4096)], vaultID: 1,
                                            into: "/")
        await #expect(throws: TransferError.handshake(.serverNotVerified)) {
            _ = try await uploader.upload(record) { reports.add($0) }
        }
        #expect(server.requests.count == 1)  // asked once, never again
        #expect(reroutes.withLock { $0 } == 0)
        #expect(reports.all.allSatisfy { $0.waiting == nil })
    }

    /// A dropped connection is still retried, and the wait is reported with its reason, then cleared.
    ///
    /// Worth: catches a dropped connection given up at once, or a wait not reported (or never cleared) in the
    /// Transfers panel (the node in memory drops every request).
    @Test func aRetryIsReportedWhileTheUploaderWaits() async throws {
        let server = MemoryNode.start { _ in .init(status: 500, dropInsteadOfAnswering: true) }
        defer { server.stop() }
        let source = try Self.file()
        defer { try? FileManager.default.removeItem(at: source) }
        let transfers = try server.transfers()
        defer { transfers.invalidate() }
        var policy = ResumableUploader.Policy()
        policy.sessionRetries = 1
        policy.backoff = .zero
        let uploader = ResumableUploader(transfers: transfers, monitor: TransferMonitor(node: "trust-test"), policy: policy)
        let reports = Reports()
        let record = ResumableUploader.plan([.init(source: source, relativePath: "a.bin", size: 4096)], vaultID: 1,
                                            into: "/")
        do {
            _ = try await uploader.upload(record) { reports.add($0) }
            Issue.record("the upload should have failed")
        } catch {
            guard case .connection = error else {
                Issue.record("expected a connection failure, got \(error)")
                return
            }
        }
        let all = reports.all
        let waiting = try #require(all.firstIndex { $0.waiting != nil })
        guard case .connection? = all[waiting].waiting else {
            Issue.record("the wait should name the dropped connection")
            return
        }
        #expect(all[(waiting + 1)...].contains { $0.waiting == nil })
    }
}

/// The progress reports an upload made, in order.
private final class Reports: Sendable {
    private let reports = Mutex<[VaultLanes.UploadProgress]>([])
    func add(_ report: VaultLanes.UploadProgress) { reports.withLock { $0.append(report) } }
    var all: [VaultLanes.UploadProgress] { reports.withLock { $0 } }
}

/// Accepts connections and closes them at once: a node going away while a client connects.
private final class ClosingListener: Sendable {
    let port: UInt16
    private let descriptor: Int32

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard ready else {
            close(descriptor)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                close(client)
            }
        }
    }

    func stop() {
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
    }
}
