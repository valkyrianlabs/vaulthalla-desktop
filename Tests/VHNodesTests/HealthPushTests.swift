import Foundation
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// Health by push (the server's design/health/findings.md §6): a node with `health.subscribe` is subscribed once per
/// connection, each `health.changed` refetches the findings (coalesced), and the poll slows to a safety net while
/// subscribed. Without the command, after `"subscribed": false`, a refusal or a disconnect, health is polled as before.
///
/// Nothing here sleeps: a test awaits the pulse's own subscription or refetch task, a ``HeldNode`` holds an answer for
/// exactly as long as a test needs a fetch in flight, and the poll intervals run on a ``ManualClock``.
@Suite struct HealthPushTests {
    typealias H = HealthFindingsTests

    static let findingsList = "health.findings.list"

    /// A negotiated node with every command, or without the push commands (a node from before them).
    static func negotiated(withPush: Bool) -> NodeProtocol {
        let push: Set<String> = [WsCommand.healthSubscribe.rawValue, WsCommand.healthUnsubscribe.rawValue]
        let commands = Set(WsCommand.allCases.map(\.rawValue)).filter { withPush || !push.contains($0) }
        return NodeProtocol(state: .negotiated, version: 1, serverRange: 1...1, capabilities: [], commands: commands)
    }

    /// A node with one warning whose state the test changes; it answers the subscription with revision 3.
    static func pushingNode(subscribe: ScriptedNode.Reply = .ok(["revision": 3])) -> (HeldNode, Shared<String>) {
        let node = FleetSamples.scriptedNode(status: "warning")
        let state = Shared("active")
        node.answer(findingsList) { _ in
            .ok(["health": FleetSamples.json(H.findings([H.finding("system.fuse.error_rate_elevated", "warning",
                                                                   state: state.value)]))])
        }
        node.answer("health.subscribe") { _ in subscribe }
        return (HeldNode(node), state)
    }

    @MainActor
    static func pulse(_ node: HeldNode, withPush: Bool = true, intervals: NodePulse.Intervals = fast(),
                      clock: ManualClock = ManualClock()) -> NodePulse {
        let queries = NodeQueries(transport: node, clock: clock)
        queries.protocolChanged(negotiated(withPush: withPush))
        return NodePulse(queries: queries, intervals: intervals)
    }

    /// No floor between pushed refetches: none of these tests is about it.
    static func fast() -> NodePulse.Intervals {
        var intervals = NodePulse.Intervals()
        intervals.pushRefetchFloor = .zero
        return intervals
    }

    /// Online, and subscribed once the node answered.
    @MainActor
    static func connect(_ pulse: NodePulse) async {
        pulse.connectionChanged(online: true)
        await pulse.pendingSubscription?.value
    }

    @MainActor
    static func state(_ pulse: NodePulse) -> HealthFindings.State? { pulse.digest.health.value?.alerts.first?.state }

    // MARK: Subscribing

    /// Worth: one subscription per connection (again after a reconnect), and the background check rests on the push
    /// instead of polling.
    @MainActor @Test func subscribesOncePerConnectionAndTheBackgroundCheckRestsWhileSubscribed() async throws {
        let (node, _) = Self.pushingNode()
        let pulse = Self.pulse(node)
        await Self.connect(pulse)
        #expect(pulse.isFollowingPush)
        #expect(node.count(of: "health.subscribe") == 1)

        // The first check fetches; the next ones rest on the push while the answer is fresher than the safety net.
        await pulse.checkHealth()
        await pulse.checkHealth()
        await pulse.checkHealth()
        #expect(node.count(of: Self.findingsList) == 1)
        #expect(node.count(of: "stats.dashboard.severity") == 0)

        // A new connection subscribes again: the server's subscription ended with the old one.
        pulse.connectionChanged(online: false)
        #expect(!pulse.isFollowingPush)
        await Self.connect(pulse)
        #expect(pulse.isFollowingPush)
        #expect(node.count(of: "health.subscribe") == 2)
    }

    /// Worth: an event refetches the findings and the overview; a stale or repeated revision asks nothing.
    @MainActor @Test func anEventRefetchesTheFindingsAndTheOverview() async throws {
        let (node, state) = Self.pushingNode()
        let pulse = Self.pulse(node)
        await Self.connect(pulse)
        await pulse.checkHealth()
        #expect(Self.state(pulse) == .active)
        let overviews = node.count(of: "stats.dashboard.overview")

        // Someone acknowledged it in the console: the node says so, and the pulse asks.
        state.value = "acknowledged"
        pulse.healthChanged(HealthChange(revision: 4, overallStatus: "warning", errorCount: 0, warningCount: 1,
                                         unattendedErrorCount: 0, unattendedWarningCount: 0))
        await pulse.pushRefetchTask?.value
        #expect(Self.state(pulse) == .acknowledged)
        #expect(node.count(of: Self.findingsList) == 2)
        #expect(node.count(of: "stats.dashboard.overview") == overviews + 1)

        // An event no newer than one already seen asks nothing; neither does one older than the subscription.
        pulse.healthChanged(HealthChange(revision: 4))
        pulse.healthChanged(HealthChange(revision: 2))
        #expect(pulse.pushRefetchTask == nil, "no refetch was started")
        #expect(node.count(of: Self.findingsList) == 2)
    }

    /// Worth: events during a refetch fold into exactly one more, which sees the newest state.
    @MainActor @Test func eventsDuringARefetchFoldIntoOneMoreAndTheNewestWins() async throws {
        let (node, state) = Self.pushingNode()
        let pulse = Self.pulse(node)
        await Self.connect(pulse)
        node.hold(Self.findingsList)

        pulse.healthChanged(HealthChange(revision: 4))
        let refetch = try #require(pulse.pushRefetchTask)
        try await waitUntil("the first refetch asked", signals: [node.changes]) {
            node.count(of: Self.findingsList) == 1
        }
        // Three more while the first is in flight: one more refetch, after it, sees the latest state.
        state.value = "silenced"
        pulse.healthChanged(HealthChange(revision: 5))
        pulse.healthChanged(HealthChange(revision: 6))
        pulse.healthChanged(HealthChange(revision: 7))
        #expect(pulse.pushRefetchTask == refetch, "folded into the refetch under way")
        node.release(Self.findingsList)
        await refetch.value
        #expect(Self.state(pulse) == .silenced)
        #expect(node.count(of: Self.findingsList) == 2)
        #expect(pulse.pushRefetchTask == nil)
    }

    /// Worth: a fetch asked just before the change (its answer may predate it) is followed by a fresh one.
    @MainActor @Test func aFetchUnderWayWhenTheEventArrivesIsFollowedByAFreshOne() async throws {
        let (node, state) = Self.pushingNode()
        let pulse = Self.pulse(node)
        await Self.connect(pulse)
        node.hold(Self.findingsList)
        // A poll asked just before the change: its answer, made when it arrived, predates it.
        let poll = Task { await pulse.findings.refresh() }
        try await waitUntil("the poll asked", signals: [node.changes]) { node.count(of: Self.findingsList) == 1 }
        state.value = "acknowledged"
        pulse.healthChanged(HealthChange(revision: 4))
        let refetch = try #require(pulse.pushRefetchTask)
        // Let the refetch start (main-actor jobs run in order) so it finds the poll in flight.
        for _ in 0..<3 { await Task.yield() }
        node.release(Self.findingsList)
        await poll.value
        await refetch.value
        #expect(node.count(of: Self.findingsList) == 2)
        #expect(Self.state(pulse) == .acknowledged)
    }

    // MARK: Falling back

    /// Worth: `"subscribed": false` (permission lost) ends following and every check polls again.
    @MainActor @Test func subscribedFalseFallsBackToPolling() async throws {
        let (node, _) = Self.pushingNode()
        let pulse = Self.pulse(node)
        await Self.connect(pulse)
        await pulse.checkHealth()
        await pulse.checkHealth()
        #expect(node.count(of: Self.findingsList) == 1)

        // The account lost admin.stats.view: the last event says so, and every check asks again.
        pulse.healthChanged(HealthChange(revision: 9, subscribed: false))
        #expect(!pulse.isFollowingPush)
        await pulse.checkHealth()
        await pulse.checkHealth()
        #expect(node.count(of: Self.findingsList) == 3)
    }

    /// Worth: a node without the command is never sent it, and a refused subscription keeps polling.
    @MainActor @Test func anOlderNodeOrARefusedSubscriptionKeepsPolling() async throws {
        // A node from before the push: nothing is sent, every check asks as before.
        let (older, _) = Self.pushingNode()
        let pulse = Self.pulse(older, withPush: false)
        pulse.connectionChanged(online: true)
        #expect(pulse.pendingSubscription == nil)
        await pulse.checkHealth()
        await pulse.checkHealth()
        #expect(older.count(of: "health.subscribe") == 0)
        #expect(!pulse.isFollowingPush)
        #expect(older.count(of: Self.findingsList) == 2)

        // An account without admin.stats.view is refused: polling as before.
        let (refusing, _) = Self.pushingNode(subscribe: .refuse("Needs admin.stats.view.", code: "denied"))
        let refused = Self.pulse(refusing)
        await Self.connect(refused)
        #expect(refusing.count(of: "health.subscribe") == 1)
        #expect(!refused.isFollowingPush)
        await refused.checkHealth()
        await refused.checkHealth()
        #expect(refusing.count(of: Self.findingsList) == 2)
    }

    /// Worth: the answer to a subscription sent on a connection that is gone doesn't turn following on.
    @MainActor @Test func anAnswerToAnEarlierConnectionsSubscriptionIsIgnored() async throws {
        let base = FleetSamples.scriptedNode(status: "warning")
        base.answer("health.subscribe") { _ in .ok(["revision": 1]) }
        let node = HeldNode(base)
        node.hold("health.subscribe")
        let pulse = Self.pulse(node)
        pulse.connectionChanged(online: true)
        let subscription = try #require(pulse.pendingSubscription)
        try await waitUntil("the subscription asked", signals: [node.changes]) { node.count(of: "health.subscribe") == 1 }
        pulse.connectionChanged(online: false)
        node.release("health.subscribe")
        await subscription.value
        #expect(node.answered("health.subscribe") == 1, "the answer came")
        #expect(!pulse.isFollowingPush)
    }

    /// Worth: the window's health poll runs at its interval, slows to the safety net while subscribed, and resumes
    /// when the subscription ends.
    @MainActor @Test func theWindowsHealthPollSlowsWhileSubscribed() async throws {
        let clock = ManualClock()
        let (node, _) = Self.pushingNode()
        var intervals = Self.fast()
        intervals.health = .milliseconds(100)
        let pulse = Self.pulse(node, intervals: intervals, clock: clock)
        let watching = Task { await pulse.observe() }
        defer { watching.cancel() }

        /// The overview's and the findings' polls, both due in `interval`.
        func healthPolls(dueIn interval: Duration) async throws {
            try await waitUntil("both health polls due in \(interval)", signals: [clock.changes]) {
                clock.pending.filter { $0 == interval }.count == 2
            }
        }

        // Polled at the normal interval while not subscribed.
        for _ in 0..<2 {
            try await healthPolls(dueIn: .milliseconds(100))
            let before = node.count(of: Self.findingsList)
            clock.advance(by: .milliseconds(100))
            try await waitUntil("the findings polled", signals: [node.changes]) {
                node.count(of: Self.findingsList) == before + 1
            }
        }

        // Subscribed: the health polls move to the 600 s safety net, so nothing is due within the normal interval.
        await Self.connect(pulse)
        #expect(pulse.isFollowingPush)
        try await waitUntil("the health polls on the safety net", signals: [clock.changes]) {
            let pending = clock.pending
            return !pending.contains { $0 <= .seconds(1) } && pending.filter { $0 > .seconds(500) }.count == 2
        }
        // The count records an arrival. Let the query timestamp its answer before advancing the virtual clock.
        try await waitUntil("the last findings answer settled") { !pulse.findings.isFetching }
        let settled = node.count(of: Self.findingsList)
        clock.advance(by: .milliseconds(500))
        #expect(node.count(of: Self.findingsList) == settled)

        // The subscription ends: the normal interval again, at once since the last answer is older than it.
        pulse.healthChanged(HealthChange(revision: 9, subscribed: false))
        try await waitUntil("the findings polled again", signals: [node.changes]) {
            node.count(of: Self.findingsList) == settled + 1
        }
        try await healthPolls(dueIn: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        try await waitUntil("the findings polled at the interval", signals: [node.changes]) {
            node.count(of: Self.findingsList) == settled + 2
        }
    }

    // MARK: The event

    /// Worth: only a `health.changed` frame with a revision and no request id is read as the event.
    @Test func theEventIsReadFromItsFrame() {
        func frame(_ command: String, _ data: JSONValue?, requestId: String? = nil) -> UnsolicitedMessage {
            UnsolicitedMessage(command: command, status: nil, requestId: requestId, data: data, message: nil,
                               frame: .null)
        }
        let full = HealthChange(frame("health.changed", [
            "revision": 12, "overall_status": "error", "error_count": 1, "warning_count": 2,
            "unattended_error_count": 0, "unattended_warning_count": 2,
        ]))
        #expect(full == HealthChange(revision: 12, overallStatus: "error", errorCount: 1, warningCount: 2,
                                     unattendedErrorCount: 0, unattendedWarningCount: 2))
        #expect(HealthChange(frame("health.changed", ["revision": 13, "subscribed": false]))?.subscribed == false)
        #expect(HealthChange(frame("fs.changed", ["vault_id": 1, "revision": 3])) == nil)
        #expect(HealthChange(frame("health.changed", ["overall_status": "ok"])) == nil)
        #expect(HealthChange(frame("health.changed", ["revision": 1], requestId: "r1")) == nil)
    }
}
