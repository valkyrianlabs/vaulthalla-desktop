import Foundation
import Synchronization
import Testing
import VHCore
@testable import VHNodes

/// Sign-out fails closed (desktop#7): keys go and nodes return to unpaired whatever the nodes answer. The revoke
/// timeout runs on a ``ManualClock``.
@Suite struct SignOutTests {
    private struct Refused: Error, CustomStringConvertible {
        var description: String { "refused" }
    }

    private static func node(_ id: String, paired deviceID: String? = nil) -> Node {
        Node(id: NodeID(rawValue: id), displayName: id, endpoint: NodeEndpoint(host: "\(id).local"),
             pairing: deviceID.map { .paired(serverSPKISHA256: Data(repeating: 1, count: 32), deviceID: $0, since: .now) }
                ?? .unpaired)
    }

    @MainActor private final class Log {
        var revoked: [String] = []
        var forgotten: [NodeID] = []
        var domainsRemoved = 0
    }

    /// Worth: every paired node is asked to revoke, Finder's vaults go, and every node is forgotten, unpaired ones too.
    @Test @MainActor func revokesPairedNodesAndForgetsEveryNode() async throws {
        let log = Log()
        let nodes = [Self.node("a", paired: "dev-a"), Self.node("b"), Self.node("c", paired: "dev-c")]
        let clock = ManualClock()
        let report = await SignOut.run(nodes, revokeTimeout: .seconds(5), clock: clock.time) { target in
            await MainActor.run { log.revoked.append(target.deviceID) }
        } removeDomains: {
            await MainActor.run { log.domainsRemoved += 1 }
        } forget: { id in
            await MainActor.run { log.forgotten.append(id) }
        }
        #expect(Set(log.revoked) == ["dev-a", "dev-c"])
        #expect(Set(report.revoked) == [NodeID(rawValue: "a"), NodeID(rawValue: "c")])
        #expect(report.notRevoked.isEmpty)
        #expect(log.domainsRemoved == 1)
        #expect(log.forgotten == nodes.map(\.id), "unpaired nodes too: they may keep an earlier attempt's key")
        // The revoke timers outlive the revokes they bounded: let them run out.
        try await clock.tick(.seconds(5), whenSleeping: 2)
    }

    /// Worth: fail closed: a refusing node and a silent one that ignores cancellation still lose their keys, and the
    /// silent one can't hold sign-out past the revoke timeout.
    @Test @MainActor func aRefusingOrSilentNodeStillLosesItsKey() async throws {
        let log = Log()
        let nodes = [Self.node("refuses", paired: "dev-r"), Self.node("silent", paired: "dev-s")]
        let clock = ManualClock()
        let silence = Silence()
        defer { silence.end() }
        // The silent node ignores cancellation too: sign-out must not wait for it.
        let signingOut = Task { @MainActor in
            await SignOut.run(nodes, revokeTimeout: .seconds(5), clock: clock.time) { target in
                if target.deviceID == "dev-r" { throw Refused() }
                await silence.wait()
            } removeDomains: {
                throw Refused()
            } forget: { id in
                await MainActor.run { log.forgotten.append(id) }
            }
        }
        // Both revokes are bounded by a timer on the clock; the refusal ends its own at once.
        try await clock.waitForSleepers(2, "revoke timers")
        clock.advance(by: .seconds(5))
        let report = await signingOut.value
        #expect(report.revoked.isEmpty)
        #expect(report.notRevoked[NodeID(rawValue: "refuses")] == "refused")
        #expect(report.notRevoked[NodeID(rawValue: "silent")] == SignOut.TimedOut().description)
        #expect(report.domainProblem == "refused")
        #expect(log.forgotten == nodes.map(\.id))
    }

    /// Worth: only paired nodes are asked, by the device id each knows this Mac by.
    @Test func targetsAreThePairedNodes() {
        let revoked = Node(id: NodeID(rawValue: "r"), displayName: "r", endpoint: NodeEndpoint(host: "r"),
                           pairing: .revoked(at: .now))
        #expect(SignOut.targets([Self.node("a", paired: "dev-a"), Self.node("b"), revoked])
                == [SignOut.Target(node: NodeID(rawValue: "a"), deviceID: "dev-a")])
    }
}

/// A revoke that never answers and ignores cancellation, until the test ends it (so nothing is left waiting).
private final class Silence: Sendable {
    private let state = Mutex<(ended: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ended = state.withLock { state -> Bool in
                if !state.ended { state.waiters.append(continuation) }
                return state.ended
            }
            if ended { continuation.resume() }
        }
    }

    func end() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.ended = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}
