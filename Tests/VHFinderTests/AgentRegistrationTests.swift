import Foundation
import Testing
import VHFinder

struct AgentRegistrationTests {
    private static let statuses: [AgentServiceStatus] = [.notRegistered, .enabled, .requiresApproval, .notFound, .unknown(99)]

    /// Worth: catches the 0.12.0 defect (a never-registered agent reports `.notFound` on a clean install and was never
    /// registered, so Finder went stale with Desktop closed), and any status that changes the registration on a guess.
    @Test func everyStatusHasADeliberateAction() {
        let withVaults = Self.statuses.map { AgentRegistration.action(hasDomains: true, status: $0) }
        #expect(withVaults == [.register, .none(reason: "registered"), .none(reason: "needs approval in System Settings"),
                               .register, .none(reason: "unknown status 99")])
        let withoutVaults = Self.statuses.map { AgentRegistration.action(hasDomains: false, status: $0) }
        #expect(withoutVaults == [.none(reason: "not registered, no vault in Finder"), .unregister, .unregister,
                                  .none(reason: "not registered, no vault in Finder"), .none(reason: "unknown status 99")])
    }

    /// Worth: catches the Finder tab calling a registered agent running without a recent check-in, hiding a failed
    /// registration behind the status, or showing the agent while no vault is in Finder.
    @Test func settingsShowsTheAgentsRealState() {
        let now = Date(timeIntervalSince1970: 10_000)
        let recent = now.addingTimeInterval(-60)
        let stale = now.addingTimeInterval(-AgentRegistration.heartbeatWindow - 1)
        func state(_ status: AgentServiceStatus, vaults: Bool = true, failure: String? = nil,
                   heartbeat: Date? = nil) -> AgentState {
            AgentRegistration.state(hasDomains: vaults, status: status, failure: failure, heartbeat: heartbeat, now: now)
        }
        #expect(state(.enabled, heartbeat: recent) == .running(lastCheck: recent))
        #expect(state(.enabled, heartbeat: stale) == .notRunning(lastCheck: stale))
        #expect(state(.enabled) == .notRunning(lastCheck: nil))
        #expect(state(.requiresApproval) == .needsApproval)
        #expect(state(.notRegistered) == .notRegistered)
        #expect(state(.notFound) == .notRegistered)
        #expect(state(.notFound, failure: "Operation not permitted") == .failed("Operation not permitted"))
        if case .failed = state(.unknown(7)) {} else { Issue.record("an unknown status is shown as a problem") }
        for status in Self.statuses {
            #expect(state(status, vaults: false) == .notNeeded, "\(status)")
        }
    }

    /// Worth: catches the agent's check-in not reaching the Finder tab (a key or encoding mismatch).
    @Test func heartbeatRoundTrips() {
        let defaults = MemoryDefaults()
        #expect(AgentHeartbeat.read(defaults) == nil)
        let at = Date(timeIntervalSince1970: 1_234_567)
        AgentHeartbeat.record(at, to: defaults)
        #expect(AgentHeartbeat.read(defaults) == at)
    }
}
