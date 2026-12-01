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

    // MARK: Pins, by IP and by host name

    @Test(arguments: ["127.0.0.1", "localhost"])
    func theRequestClientAcceptsOnlyThePinnedKey(host: String) async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let good = try DeviceHTTPClient(configuration: Self.configuration(host: host, port: server.port, pin: Self.pin))
        defer { good.invalidate() }
        let (_, response) = try await good.download(vaultID: 1, path: "/a")
        #expect(response.statusCode == 200)

        let before = server.requests.count
        let wrong = try DeviceHTTPClient(configuration: Self.configuration(host: host, port: server.port,
                                                                           pin: Self.wrongPin))
        defer { wrong.invalidate() }
        await #expect(throws: DeviceHTTPError.pinMismatch(observedSPKISHA256: Self.pin)) {
            _ = try await wrong.download(vaultID: 1, path: "/a")
        }
        #expect(server.requests.count == before)
    }

    @Test(arguments: ["127.0.0.1", "localhost"])
    func theStreamingClientAcceptsOnlyThePinnedKey(host: String) async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let source = try Self.file()
        defer { try? FileManager.default.removeItem(at: source) }

        let good = try DeviceTransferClient(configuration: Self.configuration(host: host, port: server.port, pin: Self.pin))
        defer { good.invalidate() }
        var request = URLRequest(url: try good.http.url(path: "/upload/content"))
        request.httpMethod = "PUT"
        let (_, response) = try await good.upload(request, fromFile: source) { _, _ in }
        #expect(response.statusCode == 200)

        let before = server.requests.count
        let wrong = try DeviceTransferClient(configuration: Self.configuration(host: host, port: server.port,
                                                                               pin: Self.wrongPin))
        defer { wrong.invalidate() }
        await #expect(throws: TransferError.pinMismatch) {
            _ = try await wrong.upload(request, fromFile: source) { _, _ in }
        }
        #expect(server.requests.count == before)
    }

    // MARK: A failed handshake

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

    @Test func aFailedHandshakeIsReportedAsSuch() async throws {
        let server = try await Self.server(tls12Only: true)
        defer { server.stop() }
        let http = try DeviceHTTPClient(configuration: Self.configuration(host: "127.0.0.1", port: server.port,
                                                                          pin: Self.pin))
        defer { http.invalidate() }
        await #expect(throws: DeviceHTTPError.handshake(.serverNotVerified)) {
            _ = try await http.download(vaultID: 1, path: "/a")
        }
        #expect(server.requests.isEmpty)
    }

    /// The reported bug's second half: the uploader used to wait for another route, back off and retry five times.
    @Test func theUploaderGivesUpAtOnceOnAFailedHandshake() async throws {
        let server = try await Self.server(tls12Only: true)
        defer { server.stop() }
        let source = try Self.file()
        defer { try? FileManager.default.removeItem(at: source) }
        let transfers = try DeviceTransferClient(configuration: Self.configuration(host: "127.0.0.1", port: server.port,
                                                                                   pin: Self.pin))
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
        let started = ContinuousClock.now
        await #expect(throws: TransferError.handshake(.serverNotVerified)) {
            _ = try await uploader.upload(record) { reports.add($0) }
        }
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(reroutes.withLock { $0 } == 0)
        #expect(reports.all.allSatisfy { $0.waiting == nil })
    }

    /// A dropped connection is still retried, and the wait is reported with its reason, then cleared.
    @Test func aRetryIsReportedWhileTheUploaderWaits() async throws {
        let server = try await Self.server { _ in .init(status: 500, dropInsteadOfAnswering: true) }
        defer { server.stop() }
        let source = try Self.file()
        defer { try? FileManager.default.removeItem(at: source) }
        let transfers = try DeviceTransferClient(configuration: Self.configuration(host: "127.0.0.1", port: server.port,
                                                                                   pin: Self.pin))
        defer { transfers.invalidate() }
        var policy = ResumableUploader.Policy()
        policy.sessionRetries = 1
        policy.backoff = .milliseconds(10)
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
