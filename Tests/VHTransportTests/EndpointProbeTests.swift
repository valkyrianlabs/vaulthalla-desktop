import Foundation
import Network
import Testing
import VHCore
@testable import VHTransport

/// The endpoint probe (the server's transfer protocol §2): a TLS 1.3 handshake with the device identity against the
/// node's pins, never TCP alone; and the client-side address classification.
///
/// Worth: catches a probe that passes a server whose key isn't pinned, fails one that is, or reads a refused port, an
/// unknown name or a TLS failure as something else (the pin check and the failure reading, in memory); and
/// addresses put in the wrong class. The real handshake is the one integration test.
@Suite struct EndpointProbeTests {
    private var pin: Data { WsClientTLSTests.data(hex: WsClientTLSTests.serverSPKI) }

    /// A connection object that is never started: what the failure reading takes for its path (none here).
    private var idle: NWConnection { NWConnection(host: "127.0.0.1", port: 9, using: .tcp) }

    @Test func thePinCheckTakesAPinnedKeyOrAnyBeforePairing() {
        let pinned = ProbeRun(pins: [Data(repeating: 9, count: 32), pin], requiresHandshake: true)
        #expect(pinned.verify(pin))
        #expect(!ProbeRun(pins: [Data(repeating: 7, count: 32)], requiresHandshake: true).verify(pin))
        #expect(ProbeRun(pins: [], requiresHandshake: false).verify(pin))  // trust on first use
    }

    @Test func failuresReadAsTheirCause() {
        let run = ProbeRun(pins: [pin], requiresHandshake: true)
        #expect(run.failure(.posix(.ECONNREFUSED), idle).outcome == .refused)
        #expect(run.failure(.posix(.ECONNRESET), idle).outcome == .refused)
        #expect(run.failure(.posix(.ETIMEDOUT), idle).outcome == .timeout)
        #expect(run.failure(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)), idle).outcome == .unresolved)
        guard case .tlsError = run.failure(.tls(errSSLHandshakeFail), idle).outcome else {
            Issue.record("a TLS failure isn't a TLS error")
            return
        }
    }

    @Test func aKeyThatFailedThePinIsAMismatchWhateverTheConnectionSays() {
        let run = ProbeRun(pins: [Data(repeating: 7, count: 32)], requiresHandshake: true)
        #expect(!run.verify(pin))
        #expect(run.failure(.tls(errSSLHandshakeFail), idle).outcome == .identityMismatch)
        #expect(run.failure(.posix(.ECONNRESET), idle).outcome == .identityMismatch)
    }

    @Test func withoutAnIdentityAPinnedKeyIsAPassWhenTheServerEndsTheHandshake() {
        let run = ProbeRun(pins: [pin], requiresHandshake: false)
        #expect(run.verify(pin))
        let result = run.failure(.posix(.ECONNRESET), idle)
        #expect(result.outcome == .ok && result.matchedPin == pin && result.rtt != nil)
        // With an identity, the same end is a failure: the handshake had to finish.
        let strict = ProbeRun(pins: [pin], requiresHandshake: true)
        #expect(strict.verify(pin))
        #expect(strict.failure(.posix(.ECONNRESET), idle).outcome == .refused)
    }

    /// Worth: Network.framework's real TLS 1.3 handshake against loopback listeners: a pinned key passes with its
    /// RTT and address, another key is a mismatch, no identity lets the server's key decide, and a listener that
    /// never speaks TLS is not a pass. A boundary no fake proves.
    @Test(.enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"), .timeLimit(.minutes(1)))
    func realHandshakesAgainstLoopbackListeners() async throws {
        let server = try await TestServer.start(tls: WsClientTLSTests.serverTLS(clientSPKI: Recorded<String>()))
        defer { server.stop() }
        let endpoint = NodeEndpoint(host: "127.0.0.1", port: server.port)
        let identity = try WsClientTLSTests.identity(WsClientTLSTests.clientP12)

        let ok = await TLSEndpointProber(identity: identity, pins: [Data(repeating: 9, count: 32), pin])
            .probe(endpoint, timeout: .seconds(3))
        #expect(ok.outcome == .ok && ok.matchedPin == pin && ok.remoteAddress == "127.0.0.1")
        #expect(try #require(ok.rtt) < .seconds(1))
        let mismatch = await TLSEndpointProber(identity: identity, pins: [Data(repeating: 7, count: 32)])
            .probe(endpoint, timeout: .seconds(3))
        #expect(mismatch.outcome == .identityMismatch && mismatch.matchedPin == nil)
        #expect(await TLSEndpointProber(identity: nil, pins: [pin]).probe(endpoint, timeout: .seconds(3)).outcome == .ok)
        #expect(await TLSEndpointProber(identity: nil, pins: []).probe(endpoint, timeout: .seconds(3)).outcome == .ok)

        // Accepts TCP and never speaks TLS: the probe must time out, not count the connect.
        let plain = try await TestServer.start()
        defer { plain.stop() }
        let tcpOnly = await TLSEndpointProber(identity: identity, pins: [pin])
            .probe(NodeEndpoint(host: "127.0.0.1", port: plain.port), timeout: .milliseconds(600))
        #expect(tcpOnly.outcome != .ok)
    }

    // MARK: Classification

    @Test(arguments: [
        ("127.0.0.1", EndpointClass.loopback), ("127.8.9.1", .loopback), ("::1", .loopback),
        ("10.0.0.11", .lan), ("172.16.4.2", .lan), ("172.31.255.1", .lan), ("192.168.1.20", .lan),
        ("169.254.3.3", .lan), ("fd00::11", .lan), ("fc12::1", .lan), ("fe80::1%en0", .lan),
        ("100.64.0.1", .vpn), ("100.101.1.2", .vpn), ("100.127.255.254", .vpn),
        ("172.32.0.1", .wan), ("100.128.0.1", .wan), ("203.0.113.7", .wan), ("2001:db8::7", .wan),
        ("::ffff:10.0.0.11", .lan), ("::ffff:8.8.8.8", .wan),
    ])
    func classifiesByRange(address: String, expected: EndpointClass) {
        #expect(EndpointClassifier.classify(address: address) == expected)
    }

    @Test func tunnelInterfacesAreVPNExceptLoopback() {
        #expect(EndpointClassifier.classify(address: "10.0.0.11", interfaceName: "utun4") == .vpn)
        #expect(EndpointClassifier.classify(address: "203.0.113.7", interfaceName: "wg0") == .vpn)
        #expect(EndpointClassifier.classify(address: "203.0.113.7", interfaceName: "en0") == .wan)
        #expect(EndpointClassifier.classify(address: "127.0.0.1", interfaceName: "utun4") == .loopback)
        #expect(EndpointClassifier.classify(address: "nas.home.arpa") == nil)
    }

    @Test func estimatesHostNamesBeforeResolution() {
        #expect(EndpointClassifier.estimate(host: "localhost") == .loopback)
        #expect(EndpointClassifier.estimate(host: "vh-storage.local") == .lan)
        #expect(EndpointClassifier.estimate(host: "nas.home.arpa") == .lan)
        #expect(EndpointClassifier.estimate(host: "100.101.1.2") == .vpn)
        #expect(EndpointClassifier.estimate(host: "device.example.com") == nil)
    }
}
