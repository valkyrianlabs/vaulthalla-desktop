import Foundation
import Testing
import VHCore
import VHNodes
import VHTransport

/// Pairing that the app didn't live to finish, and keys the node already knows (desktop#9: the node had approved the
/// Mac, the relaunched app said "Not paired", and pairing again failed with "already has this Mac's key" even after
/// the key was revoked, until the node was removed and added again).
struct PairingRecoveryTests {
    private let pin = Data(repeating: 0xA1, count: 32)
    private let other = Data(repeating: 0xB2, count: 32)
    private let endpoint = NodeEndpoint(host: "lab.local")
    private var attempt: PairingAttempt { PairingAttempt(serverSPKISHA256: pin, deviceID: "key-1", at: .distantPast) }

    /// A node as the run sees it: what each probe finds and how each exchange ends, and what the run did.
    private final class FakeNode {
        var standings: [KeyStanding]
        var exchanges: [PairingRecovery.PairResult]
        var log: [String] = []
        private var keys = 1

        init(standings: [KeyStanding] = [], exchanges: [PairingRecovery.PairResult]) {
            self.standings = standings
            self.exchanges = exchanges
        }

        func run(attempt: PairingAttempt?, deviceID: String? = "key-1", startWithNewKey: Bool = false) async {
            await PairingRecovery.run(
                attempt: attempt, deviceID: deviceID, startWithNewKey: startWithNewKey,
                probe: { recorded in
                    self.log.append("probe \(recorded.deviceID)")
                    return self.standings.removeFirst()
                },
                finish: { recorded, nodeID in self.log.append("finish \(recorded.deviceID) \(nodeID ?? "-")") },
                pair: { newKey in
                    if newKey { self.keys += 1 }
                    self.log.append("pair key-\(self.keys)")
                    return (self.exchanges.removeFirst(), "key-\(self.keys)")
                },
                stop: { failure in self.log.append("stop \(failure)") })
        }
    }

    /// Worth: catches the 0.12.0 dead end, where a key the owner approved while the app was gone could only be used
    /// after removing the node; and finishing without asking the node.
    @Test func approvedWhileTheAppWasGoneFinishesWithoutANewCode() async {
        let node = FakeNode(standings: [.live(serverNodeID: "n-1")], exchanges: [])
        await node.run(attempt: attempt)
        #expect(node.log == ["probe key-1", "finish key-1 n-1"])
    }

    /// Worth: catches a revoked key being retried forever (a revoked key can never be approved again, §6) or the
    /// person having to remove the node to get a new one.
    @Test func aRevokedKeyIsReplacedOnceAndPairedAgain() async {
        let node = FakeNode(standings: [.notADevice], exchanges: [.refusedAsKnown, .ended])
        await node.run(attempt: attempt)
        #expect(node.log == ["probe key-1", "pair key-1", "pair key-2"])
    }

    /// Worth: catches a key whose request was merely lost (never approved) being thrown away: it pairs again as is.
    @Test func aKeyNeverApprovedPairsAgainWithTheSameKey() async {
        let node = FakeNode(standings: [.notADevice], exchanges: [.ended])
        await node.run(attempt: attempt)
        #expect(node.log == ["probe key-1", "pair key-1"])
    }

    /// Worth: catches the conflict refusal stopping the person (0.12.0) when the attempt can still be finished, and
    /// a second probe after the refusal when the first one already answered.
    @Test func aConflictProbesOnceThenDecides() {
        #expect(PairingRecovery.afterConflict(attempt: attempt, deviceID: "key-1", probed: nil, keyIsNew: false)
            == .probe(attempt))
        #expect(PairingRecovery.afterConflict(attempt: attempt, deviceID: "key-1", probed: .live(serverNodeID: nil),
                                              keyIsNew: false) == .finish(attempt, serverNodeID: nil))
        #expect(PairingRecovery.afterConflict(attempt: attempt, deviceID: "key-1", probed: .notADevice,
                                              keyIsNew: false) == .pair(newKey: true))
    }

    /// Worth: catches a known key with no attempt on record (the state 0.12.0 left behind) staying stuck, or being
    /// pinned to a server key no code comparison vouched for.
    @Test func aKnownKeyWithoutAnAttemptGetsANewKey() async {
        let node = FakeNode(exchanges: [.refusedAsKnown, .ended])
        await node.run(attempt: nil)
        #expect(node.log == ["pair key-1", "pair key-2"])
    }

    /// Worth: catches trusting another server key at the address: only a new code comparison can pin it.
    @Test func anotherServerKeyIsNeverFinishedWith() async {
        let node = FakeNode(standings: [.serverKeyDiffers], exchanges: [.refusedAsKnown, .ended])
        await node.run(attempt: attempt)
        #expect(node.log == ["probe key-1", "pair key-1", "pair key-2"])
    }

    /// Worth: catches deleting a key that may still work because the node didn't answer: it stops with the key kept.
    @Test func anUnreachableNodeAfterAConflictKeepsTheKey() async {
        let node = FakeNode(standings: [.unreachable(endpoint: "lab.local:36972")], exchanges: [.refusedAsKnown])
        await node.run(attempt: attempt, deviceID: "key-1")
        #expect(node.log == ["probe key-1", "pair key-1", "stop unreachable(endpoint: \"lab.local:36972\")"])
        #expect(PairingRecovery.after(.undecided("tls"), attempt: attempt, refusedAsKnown: true) == .stop(.server("tls")))
        #expect(PairingRecovery.after(.undecided("tls"), attempt: attempt, refusedAsKnown: false) == .pair(newKey: false))
    }

    /// Worth: catches an endless loop when even a fresh key is refused, and a stale attempt (recorded for a key since
    /// replaced) being probed.
    @Test func aFreshKeyRefusedStopsAndStaleAttemptsAreIgnored() async {
        let node = FakeNode(exchanges: [.refusedAsKnown])
        await node.run(attempt: attempt, startWithNewKey: true)
        #expect(node.log == ["pair key-2", "stop alreadyPaired"])
        #expect(PairingRecovery.first(attempt: attempt, deviceID: "key-9") == .pair(newKey: false))
        #expect(PairingRecovery.first(attempt: attempt, deviceID: nil) == .pair(newKey: false))
    }

    /// Worth: catches a probe read the wrong way: a pairing-only connection (device_unknown) taken for a device, a
    /// server naming another key taken for the pinned one, or an unreachable node taken for a revocation.
    @Test func probesAreClassified() {
        func classify(_ handshake: EndpointProbeResult.Outcome, _ reply: Result<String, WsError>?) -> KeyStanding {
            KeyStanding.classify(handshake: handshake, reply: reply, pin: pin, endpoint: endpoint)
        }
        let hex = pin.map { String(format: "%02x", $0) }.joined()
        let otherHex = other.map { String(format: "%02x", $0) }.joined()
        #expect(classify(.ok, .success(hex)) == .live(serverNodeID: nil))
        #expect(classify(.ok, .success(otherHex)) == .serverKeyDiffers)
        #expect(classify(.ok, .failure(.refused(code: "device_unknown", message: "x"))) == .notADevice)
        #expect(classify(.ok, .failure(.disconnected)) == .unreachable(endpoint: endpoint.description))
        #expect(classify(.identityMismatch, nil) == .serverKeyDiffers)
        #expect(classify(.timeout, nil) == .unreachable(endpoint: endpoint.description))
        #expect(classify(.refused, nil) == .unreachable(endpoint: endpoint.description))
        #expect(classify(.tlsError("bad"), nil) == .undecided("bad"))
    }

    /// Worth: catches the attempt not surviving the registry (so a crash loses it), or a malformed one costing the
    /// whole node record.
    @Test func theAttemptIsKeptInTheNodeRecord() throws {
        var node = Node(id: NodeID(rawValue: "n"), displayName: "lab", endpoint: endpoint)
        node.pairingAttempt = PairingAttempt(serverSPKISHA256: pin, deviceID: "key-1",
                                             at: Date(timeIntervalSince1970: 100))
        let data = try JSONEncoder().encode(node)
        #expect(try JSONDecoder().decode(Node.self, from: data) == node)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["pairingAttempt"] = ["deviceID": 7]
        let damaged = try JSONDecoder().decode(Node.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(damaged.pairingAttempt == nil)
        #expect(damaged.displayName == "lab")
        object["pairingAttempt"] = nil
        #expect(try JSONDecoder().decode(Node.self, from: JSONSerialization.data(withJSONObject: object))
            .pairingAttempt == nil)
    }
}
