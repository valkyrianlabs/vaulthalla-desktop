import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHNodes
import VHTransport

/// A prober that answers from a script, after a scripted delay on the test's clock, and records when each probe
/// started.
final class FakeProber: EndpointProbing {
    struct Step: Sendable {
        var delay: Duration
        var result: EndpointProbeResult
    }

    private let script: [String: Step]
    private let clock: ManualClock
    let origin: ManualClock.Instant
    private let started = Mutex<[(host: String, at: Duration)]>([])

    init(_ script: [String: Step], clock: ManualClock) {
        self.script = script
        self.clock = clock
        origin = clock.now
    }

    /// The hosts probed, in the order they started, with when (since the prober was made).
    var starts: [(host: String, at: Duration)] { started.withLock { $0 } }
    var order: [String] { starts.map(\.host) }

    func probe(_ endpoint: NodeEndpoint, timeout: Duration) async -> EndpointProbeResult {
        started.withLock { $0.append((endpoint.host, origin.duration(to: clock.now))) }
        let step = script[endpoint.host] ?? Step(delay: .milliseconds(5), result: .init(outcome: .refused))
        do {
            try await clock.sleep(for: min(step.delay, timeout))
        } catch {
            return EndpointProbeResult(outcome: .timeout)
        }
        return step.delay > timeout ? EndpointProbeResult(outcome: .timeout) : step.result
    }

    static func ok(after delay: Duration = .milliseconds(5), address: String? = nil, interface: String? = nil,
                   pin: Data = Data([1])) -> Step {
        Step(delay: delay, result: EndpointProbeResult(outcome: .ok, rtt: .milliseconds(2), remoteAddress: address,
                                                       interfaceName: interface, matchedPin: pin))
    }

    static func fail(_ outcome: EndpointProbeResult.Outcome, after delay: Duration = .milliseconds(5)) -> Step {
        Step(delay: delay, result: EndpointProbeResult(outcome: outcome))
    }
}

/// Endpoint selection plays out in virtual time (``Simulation``): the stagger, probe delays, timeouts and the grace
/// window happen exactly when scheduled, in microseconds, the same way on every machine.
@Suite struct EndpointSelectorTests {
    let sim = Simulation()

    private func makeProber(_ script: [String: FakeProber.Step]) -> FakeProber { FakeProber(script, clock: sim.clock) }

    private func makeSelector(_ configuration: EndpointSelector.Configuration) -> EndpointSelector {
        var selector = EndpointSelector(configuration: configuration)
        selector.clock = sim.clock.time
        return selector
    }

    private func select(_ selector: EndpointSelector, _ node: Node, _ prober: FakeProber,
                        bonjour: (@Sendable (Duration) async -> [NodeEndpoint])? = nil) async throws
        -> EndpointSelection
    {
        let candidates = EndpointCandidate.candidates(for: node)
        return try await sim.run { await selector.select(candidates, prober: prober, bonjour: bonjour) }
    }

    private func node(_ host: String = "vh.example.com", port: UInt16 = 36972, advertised: [AdvertisedEndpoint] = [],
                      lastGood: LastGoodEndpoint? = nil) -> Node {
        Node(id: NodeID(rawValue: "n"), displayName: "vh", endpoint: NodeEndpoint(host: host, port: port),
             pairing: .paired(serverSPKISHA256: Data([1]), deviceID: "d", since: .now),
             serverNodeID: "node-1", endpoints: advertised, lastGood: lastGood)
    }

    private func fast() -> EndpointSelector {
        var configuration = EndpointSelector.Configuration()
        configuration.stagger = .milliseconds(60)
        // No test on this configuration is about a timeout: every scripted probe ends on its own, and the selection
        // ends with them.
        configuration.probeTimeout = .seconds(5)
        configuration.overallTimeout = .seconds(10)
        configuration.grace = .milliseconds(150)
        configuration.bonjourBrowse = .milliseconds(50)
        return makeSelector(configuration)
    }

    // MARK: Candidates

    /// Worth: the candidate list: every source merged, one entry per host and port, its sources and interface kept.
    @Test func mergesSourcesAndDeduplicatesByHostAndPort() {
        let node = node("VH.Example.com", advertised: [
            AdvertisedEndpoint(host: "127.0.0.1", port: 36972, kind: .loopback, source: "interface", interface: "lo"),
            AdvertisedEndpoint(host: "10.0.0.11", port: 36972, kind: .lan, source: "interface", interface: "enp3s0"),
            AdvertisedEndpoint(host: "vh.example.com", port: 36972, kind: .wan, source: "config"),
            AdvertisedEndpoint(host: "vh.example.com", port: 443, kind: .passthrough, source: "config"),
        ], lastGood: LastGoodEndpoint(endpoint: NodeEndpoint(host: "10.0.0.11"), at: .now, transportClass: .lan))
        let candidates = EndpointCandidate.candidates(for: node)
        #expect(candidates.map(\.endpoint.description) == [
            "127.0.0.1:36972", "[::1]:36972", "VH.Example.com:36972", "10.0.0.11:36972", "vh.example.com:443",
        ])
        #expect(candidates[0].sources == [.loopback, .advertised])
        #expect(candidates[2].sources == [.configured, .advertised])
        #expect(candidates[2].advertisedKind == .wan)
        #expect(candidates[3].sources == [.advertised, .lastGood])
        #expect(candidates[3].interface == "enp3s0")
        #expect(candidates[4].estimatedClass == .passthrough)
    }

    /// Worth: loopback is always tried, at the advertised listener port, not a passthrough port.
    @Test func loopbackIsAlwaysACandidateAtTheListenerPort() {
        let passthrough = node("vh.example.com", port: 443, advertised: [
            AdvertisedEndpoint(host: "::1", port: 36972, kind: .loopback),
        ])
        let hosts = EndpointCandidate.candidates(for: passthrough).map(\.endpoint.description)
        #expect(hosts.prefix(2) == ["127.0.0.1:36972", "[::1]:36972"])
        // Without an advertisement, the configured port.
        #expect(EndpointCandidate.candidates(for: node(port: 4443)).first?.endpoint.port == 4443)
    }

    // MARK: Ordering and choice

    /// Worth: the class actually reached decides (split horizon), not the name or the order answers came in.
    @Test func picksTheBestClassActuallyReached() async throws {
        // The configured name resolves to a LAN address (split horizon): it beats the advertised WAN one even
        // though its name alone says nothing.
        let node = node("vh.example.com", advertised: [
            AdvertisedEndpoint(host: "203.0.113.7", port: 36972, kind: .wan),
        ])
        let prober = makeProber([
            "vh.example.com": FakeProber.ok(after: .milliseconds(40), address: "10.0.0.11"),
            "203.0.113.7": FakeProber.ok(after: .milliseconds(10), address: "203.0.113.7"),
        ])
        let selection = try await select(fast(), node, prober)
        #expect(selection.chosen?.candidate.endpoint.host == "vh.example.com")
        #expect(selection.chosen?.transportClass == .lan)
        #expect(selection.report(for: NodeEndpoint(host: "127.0.0.1"))?.outcome == .refused)
    }

    /// Worth: at most four probes in flight, launched in priority order a stagger apart; what never started is
    /// reported not tried.
    @Test func probesInPriorityOrderStaggered() async throws {
        let node = node("vh.example.com", advertised: [
            AdvertisedEndpoint(host: "203.0.113.7", port: 36972, kind: .wan),
            AdvertisedEndpoint(host: "100.101.1.2", port: 36972, kind: .vpn),
            AdvertisedEndpoint(host: "10.0.0.11", port: 36972, kind: .lan),
        ])
        // Every probe hangs until cancelled, so no failure frees a slot early (that rule has its own test): only the
        // stagger spaces the launches, and the in-flight cap is all that holds back the fifth. The selection is
        // cancelled at 500 ms, when four have started and the fifth has had several stagger intervals to start, not
        // when a deadline passes: the deadline isn't what this checks.
        var configuration = EndpointSelector.Configuration()
        configuration.stagger = .milliseconds(60)
        configuration.probeTimeout = .seconds(30)
        configuration.overallTimeout = .seconds(30)
        configuration.bonjourBrowse = .milliseconds(50)
        let hang = FakeProber.fail(.timeout, after: .seconds(30))
        let prober = makeProber(["127.0.0.1": hang, "::1": hang, "10.0.0.11": hang, "100.101.1.2": hang,
                             "203.0.113.7": hang, "vh.example.com": hang])
        let selector = makeSelector(configuration)
        let candidates = EndpointCandidate.candidates(for: node)
        let selection = try await sim.run(cancelAt: .milliseconds(500)) {
            await selector.select(candidates, prober: prober)
        }
        #expect(selection.chosen == nil)
        #expect(prober.starts.count == 4)
        // The selector's own launch record.
        let launches = selection.reports
            .compactMap { report in report.launchedAfter.map { (report.candidate.endpoint.host, $0) } }
            .sorted { $0.1 < $1.1 }
        // At most four in flight, in priority order: loopback, lan, vpn. The two wan candidates are never tried.
        #expect(launches.map(\.0) == ["127.0.0.1", "::1", "10.0.0.11", "100.101.1.2"])
        #expect(launches.map(\.1) == [.zero, .milliseconds(60), .milliseconds(120), .milliseconds(180)])
        #expect(selection.reports.filter { $0.outcome == .notTried }.map(\.candidate.endpoint.host).sorted()
                == ["203.0.113.7", "vh.example.com"])
        #expect(selection.reports.filter { $0.outcome == .timeout }.count == 4)
    }

    /// Worth: a failed probe frees its slot at once instead of waiting out the stagger.
    @Test func aFailureStartsTheNextProbeAtOnce() async throws {
        let node = node("vh.example.com")
        let prober = makeProber([
            "127.0.0.1": FakeProber.fail(.refused, after: .milliseconds(1)),
            "::1": FakeProber.fail(.refused, after: .milliseconds(1)),
            "vh.example.com": FakeProber.ok(address: "203.0.113.7"),
        ])
        // A stagger longer than the whole selection (6 s by default): without the early start only the first probe
        // could ever launch, so reaching the third at all is the proof.
        var configuration = EndpointSelector.Configuration()
        configuration.stagger = .seconds(10)
        let selection = try await select(makeSelector(configuration), node, prober)
        #expect(selection.chosen?.candidate.endpoint.host == "vh.example.com")
        #expect(selection.reports.allSatisfy { $0.outcome != .notTried })
        #expect(selection.report(for: NodeEndpoint(host: "vh.example.com"))?.launchedAfter == .milliseconds(2))
    }

    /// Worth: after a success the selector waits (up to the grace window) for a better route still in flight.
    @Test func waitsBrieflyForABetterProbeStillInFlight() async throws {
        let node = node("vh.example.com", advertised: [AdvertisedEndpoint(host: "10.0.0.11", port: 36972, kind: .lan)])
        // LAN answers 80 ms after the WAN name: within the grace window, so it wins.
        let prober = makeProber([
            "10.0.0.11": FakeProber.ok(after: .milliseconds(140), address: "10.0.0.11"),
            "vh.example.com": FakeProber.ok(after: .milliseconds(5), address: "203.0.113.7"),
        ])
        var configuration = EndpointSelector.Configuration()
        configuration.stagger = .milliseconds(10)
        configuration.grace = .milliseconds(250)
        let selection = try await select(makeSelector(configuration), node, prober)
        #expect(selection.chosen?.candidate.endpoint.host == "10.0.0.11")
    }

    /// Worth: the grace window is bounded: a better route answering later doesn't hold the selection.
    @Test func theGraceWindowIsBounded() async throws {
        let node = node("vh.example.com", advertised: [AdvertisedEndpoint(host: "10.0.0.11", port: 36972, kind: .lan)])
        // The LAN probe would answer only after 5 s: far past the grace window, so the selector must not wait for it.
        let prober = makeProber([
            "10.0.0.11": FakeProber.ok(after: .seconds(5), address: "10.0.0.11"),
            "vh.example.com": FakeProber.ok(after: .milliseconds(5), address: "203.0.113.7"),
        ])
        var configuration = EndpointSelector.Configuration()
        configuration.stagger = .milliseconds(10)
        configuration.grace = .milliseconds(100)
        configuration.probeTimeout = .seconds(6)
        let selection = try await select(makeSelector(configuration), node, prober)
        // Had it waited, the LAN probe would have answered within its timeout and won: still in flight at the end
        // (a timeout) is the proof.
        #expect(selection.chosen?.candidate.endpoint.host == "vh.example.com")
        #expect(selection.chosen?.transportClass == .wan)
        #expect(selection.report(for: NodeEndpoint(host: "10.0.0.11"))?.outcome == .timeout)
    }

    /// Worth: the last good endpoint is tried first within its class and wins a tie.
    @Test func lastGoodGoesFirstWithinItsClass() async throws {
        let node = node("vh.example.com", advertised: [
            AdvertisedEndpoint(host: "10.0.0.11", port: 36972, kind: .lan),
            AdvertisedEndpoint(host: "192.168.1.5", port: 36972, kind: .lan),
        ], lastGood: LastGoodEndpoint(endpoint: NodeEndpoint(host: "192.168.1.5"), at: .now, transportClass: .lan))
        let prober = makeProber([
            "10.0.0.11": FakeProber.ok(address: "10.0.0.11"),
            "192.168.1.5": FakeProber.ok(address: "192.168.1.5"),
        ])
        let selection = try await select(fast(), node, prober)
        #expect(prober.order.prefix(3) == ["127.0.0.1", "::1", "192.168.1.5"])
        #expect(selection.chosen?.candidate.endpoint.host == "192.168.1.5")
    }

    /// Worth: a route over a tunnel interface is classed vpn, whatever its address says.
    @Test func tunnelInterfacesCountAsVPN() async throws {
        let node = node("10.8.0.1")
        let prober = makeProber(["10.8.0.1": FakeProber.ok(address: "10.8.0.1", interface: "utun3")])
        let selection = try await select(fast(), node, prober)
        #expect(selection.chosen?.transportClass == .vpn)
    }

    // MARK: Pins

    /// Worth: another server's key on one candidate (a second Vaulthalla on loopback) is no pin failure for the node.
    @Test func aMismatchElsewhereOnlyMarksThatCandidate() async throws {
        // Another Vaulthalla on this Mac answers on loopback with its own key.
        let node = node("vh.example.com")
        let prober = makeProber([
            "127.0.0.1": FakeProber.fail(.identityMismatch),
            "vh.example.com": FakeProber.ok(address: "203.0.113.7", pin: Data([2])),
        ])
        let selection = try await select(fast(), node, prober)
        #expect(selection.chosen?.candidate.isConfigured == true)
        #expect(selection.chosen?.matchedPin == Data([2]))
        #expect(selection.report(for: NodeEndpoint(host: "127.0.0.1"))?.outcome == .identityMismatch)
        #expect(!selection.configuredEndpointMismatched)
        // Loopback is tried for every node: its failures aren't "a better route wasn't used".
        #expect(selection.betterRoutesNotUsed.isEmpty)
    }

    /// Worth: the explanation of why a better advertised route wasn't used lists exactly the ones that failed.
    @Test func explainsAdvertisedBetterRoutesThatFailed() async throws {
        let node = node("vh.example.com", advertised: [
            AdvertisedEndpoint(host: "10.0.0.11", port: 36972, kind: .lan),
            AdvertisedEndpoint(host: "127.0.0.1", port: 36972, kind: .loopback),
        ])
        let prober = makeProber([
            "10.0.0.11": FakeProber.fail(.timeout, after: .milliseconds(20)),
            "vh.example.com": FakeProber.ok(address: "203.0.113.7"),
        ])
        let selection = try await select(fast(), node, prober)
        #expect(selection.chosen?.transportClass == .wan)
        #expect(selection.betterRoutesNotUsed.map(\.candidate.endpoint.host) == ["127.0.0.1", "10.0.0.11"])
    }

    /// Worth: only a mismatch on the configured endpoint with nothing verified is the pin failure (rotation, re-pair).
    @Test func aMismatchOnTheConfiguredEndpointWithNoSuccessIsTheOldPinFailure() async throws {
        let node = node("vh.example.com")
        let prober = makeProber([
            "127.0.0.1": FakeProber.fail(.identityMismatch),
            "vh.example.com": FakeProber.fail(.identityMismatch),
        ])
        let selection = try await select(fast(), node, prober)
        #expect(selection.chosen == nil)
        #expect(selection.configuredEndpointMismatched)
        // Only loopback mismatched and the configured one is unreachable: offline, not a pin failure.
        let away = makeProber(["127.0.0.1": FakeProber.fail(.identityMismatch),
                           "vh.example.com": FakeProber.fail(.timeout)])
        #expect(!(try await select(fast(), node, away)).configuredEndpointMismatched)
    }

    // MARK: Bonjour

    /// Worth: Bonjour is browsed only when nothing else verified, and an address already probed isn't probed again.
    @Test func bonjourIsTheLastSource() async throws {
        let node = node("vh-old.local")
        let browsed = Mutex(0)
        let prober = makeProber(["vh-storage.local": FakeProber.ok(address: "10.0.0.20")])
        let selection = try await select(fast(), node, prober) { _ in
            browsed.withLock { $0 += 1 }
            return [NodeEndpoint(host: "vh-old.local"), NodeEndpoint(host: "vh-storage.local")]
        }
        #expect(browsed.withLock { $0 } == 1)
        #expect(selection.usedBonjour)
        #expect(selection.chosen?.candidate.sources == [.bonjour])
        // An address already probed isn't probed again.
        #expect(prober.order.filter { $0 == "vh-old.local" }.count == 1)

        // Not browsed when something else worked.
        let reachable = makeProber(["vh-old.local": FakeProber.ok(address: "10.0.0.20")])
        let direct = try await select(fast(), node, reachable) { _ in
            browsed.withLock { $0 += 1 }
            return []
        }
        #expect(!direct.usedBonjour && browsed.withLock { $0 } == 1)
    }

    // MARK: Schedule

    /// Worth: the 5 s floor between selections for every trigger.
    @Test func neverMoreOftenThanEveryFiveSeconds() {
        var schedule = RouteSchedule()
        let now = ContinuousClock.now
        #expect(schedule.earliest(for: .connect, activeClass: nil, now: now) == now)
        schedule.recordSelection(at: now)
        #expect(schedule.isFresh(now: now + .seconds(2)))
        #expect(!schedule.isFresh(now: now + .seconds(5)))
        #expect(schedule.earliest(for: .pathChanged, activeClass: .lan, now: now + .seconds(1)) == now + .seconds(5))
        #expect(schedule.earliest(for: .laneFailure, activeClass: .lan, now: now + .seconds(9)) == now + .seconds(9))
        #expect(schedule.earliest(for: .manual, activeClass: .lan, now: now + .seconds(3)) == now + .seconds(5))
    }

    /// Worth: one drop doesn't reselect, the second in a row does.
    @Test func dropsReselectOnlyFromTheSecondInARow() {
        let schedule = RouteSchedule()
        let now = ContinuousClock.now
        #expect(schedule.earliest(for: .dropped(consecutive: 1), activeClass: .lan, now: now) == nil)
        #expect(schedule.earliest(for: .dropped(consecutive: 2), activeClass: .lan, now: now) == now)
        #expect(schedule.earliest(for: .dropped(consecutive: 5), activeClass: nil, now: now) == now)
    }

    /// Worth: a node that is simply down isn't probed every 5 s for hours; a success resets the backoff.
    @Test func dropsBackOffWhileNothingIsFound() {
        var schedule = RouteSchedule()
        let now = ContinuousClock.now
        schedule.recordSelection(at: now, verified: false)
        #expect(schedule.earliest(for: .dropped(consecutive: 3), activeClass: nil, now: now) == now + .seconds(10))
        schedule.recordSelection(at: now, verified: false)
        #expect(schedule.earliest(for: .dropped(consecutive: 4), activeClass: nil, now: now) == now + .seconds(20))
        for _ in 0..<10 { schedule.recordSelection(at: now, verified: false) }
        #expect(schedule.earliest(for: .dropped(consecutive: 9), activeClass: nil, now: now) == now + .seconds(300))
        // A path change still looks at once (after the 5 s floor), and a success resets the backoff.
        #expect(schedule.earliest(for: .pathChanged, activeClass: nil, now: now) == now + .seconds(5))
        schedule.recordSelection(at: now, verified: true)
        #expect(schedule.earliest(for: .dropped(consecutive: 2), activeClass: nil, now: now) == now + .seconds(5))
    }

    /// Worth: the periodic look for a better route runs only below lan, every 30 minutes.
    @Test func upgradesEveryThirtyMinutesOnlyBelowLAN() {
        var schedule = RouteSchedule()
        let now = ContinuousClock.now
        schedule.recordSelection(at: now)
        #expect(schedule.nextUpgrade(activeClass: .lan) == nil)
        #expect(schedule.nextUpgrade(activeClass: .loopback) == nil)
        #expect(schedule.nextUpgrade(activeClass: .vpn) == now + .seconds(1800))
        #expect(schedule.nextUpgrade(activeClass: .passthrough) == now + .seconds(1800))
        #expect(schedule.earliest(for: .upgrade, activeClass: .lan, now: now + .seconds(1800)) == nil)
        #expect(schedule.earliest(for: .upgrade, activeClass: .wan, now: now + .seconds(1800)) == now + .seconds(1800))
    }

    // MARK: Advertisement

    /// Worth: hostile or malformed advertisements are dropped candidate by candidate, never the whole list.
    @Test func decodesTheSpecExampleDefensively() throws {
        let json: JSONValue = [
            "node_id": "node-1", "port": 36972, "remote": true, "listening": true, "generated_at": 1_793_453_809,
            "candidates": [
                ["host": "127.0.0.1", "port": 36972, "kind": "loopback", "source": "interface", "interface": "lo"],
                ["host": "fd00::11", "port": 36972, "kind": "lan", "source": "interface", "interface": "enp3s0"],
                ["host": "vh-storage.local", "port": 36972, "kind": "lan", "source": "mdns"],
                ["host": "device.example.com", "port": 443, "kind": "passthrough", "source": "config"],
                ["host": "device.example.com", "port": 443, "kind": "wan"],
                ["host": "evil.example.com/ws?x=", "port": 36972],
                ["host": "a b", "port": 36972],
                ["host": "x:y", "port": 1],
                ["host": "ok.example", "port": 0],
                ["host": "ok.example", "port": 70000],
                ["host": "new.example", "port": 36972, "kind": "satellite"],
                ["port": 36972],
                "nonsense",
            ],
        ]
        let advertisement = EndpointAdvertisement(json: json)
        #expect(advertisement.nodeID == "node-1" && advertisement.port == 36972 && advertisement.remote == true)
        #expect(advertisement.generatedAt == Date(timeIntervalSince1970: 1_793_453_809))
        #expect(advertisement.candidates.map(\.endpoint.description) == [
            "127.0.0.1:36972", "[fd00::11]:36972", "vh-storage.local:36972", "device.example.com:443",
            "new.example:36972",
        ])
        #expect(advertisement.candidates[3].kind == .passthrough)
        #expect(advertisement.candidates[4].kind == nil)

        // The contract's own shape decodes the same way.
        let typed = Ws.Device.Endpoints.Response(
            nodeID: "node-1", port: 36972, remote: true, listening: true, generatedAt: 1_793_453_809,
            candidates: [.init(host: "10.0.0.11", port: 36972, kind: Ws.Device.Endpoints.Response.Candidate.Kind.lan,
                               source: "interface", interface: "enp3s0")])
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(typed))
        #expect(EndpointAdvertisement(json: encoded).candidates == [
            AdvertisedEndpoint(host: "10.0.0.11", port: 36972, kind: .lan, source: "interface", interface: "enp3s0"),
        ])
        #expect(WsEndpointAdvertisementSource.command == WsCommand.deviceEndpoints.rawValue)

        let many = JSONValue.array((0..<100).map { ["host": .string("10.0.0.\($0)"), "port": 36972] })
        #expect(EndpointAdvertisement(json: ["candidates": many]).candidates.count == EndpointAdvertisement.maxCandidates)
    }

    /// Worth: transfers are tuned for the class the route resolved to, not the endpoint's name.
    @Test func transfersAreTunedForTheSelectedRoutesClass() {
        // A name the heuristic can't place: the route's class (what it resolved to) wins.
        let named = NodeEndpoint(host: "vault.example.net", port: 36972)
        let route = NodeRoute(endpoint: named, transportClass: .lan, verifiedKey: .current, isConnected: true)
        #expect(TransferEndpointClass(endpoint: named, route: route) == .lan)
        #expect(TransferEndpointClass(endpoint: named, route: nil) == .unknown)
        // A route for another endpoint says nothing about this one: the literal-address fallback.
        let other = NodeEndpoint(host: "203.0.113.9", port: 36972)
        #expect(TransferEndpointClass(endpoint: other, route: route) == .wan)
    }
}
