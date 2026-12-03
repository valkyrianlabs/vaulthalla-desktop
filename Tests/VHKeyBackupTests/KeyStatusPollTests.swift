import Foundation
import Testing
import VHContract
import VHCore
import VHKeyBackup
import VHNodes
import VHTransport

/// ``KeyStatusPoll``, Recovery Keys' poll across nodes.
///
/// Regression (Desktop 0.6.0 crashed seconds after launch once two remote nodes were paired): the poll's task-group
/// child was `do { return (id, .success(try await …)) } catch { return (id, .failure(error)) }`. Swift 6.4's optimizer
/// stores the tuple's `id` only on the catch path, so every successful answer reached the caller with an uninitialized
/// `NodeID`, and the app crashed in the concurrency runtime (`swift::TaskGroup::offer`). Only optimized code shows it:
/// CI runs this suite with `swift test -c release` as well.
///
/// The nodes answer after a few scheduler yields instead of wall-clock delays: the miscompile is in `run`'s task-group
/// child, whatever the transport does, and the yields still make the answers complete out of order and suspend each
/// child, as the app's local and remote nodes do.
@MainActor
@Suite struct KeyStatusPollTests {
    /// Worth: catches an answer handed over under another node's id or an uninitialized one (the -O miscompile that
    /// crashed Desktop 0.6.0), and an answer lost or duplicated by the task group.
    @Test func everyAnswerArrivesUnderItsOwnNode() async {
        // Like the app's three nodes: this Mac's answering at once, two remote ones later; and one that refuses.
        let replies: [(yields: Int, refuse: Bool)] = [(0, false), (3, false), (12, false), (6, true)]
        let nodes = replies.enumerated().map { index, reply in
            KeyBackupNode(id: NodeID(rawValue: "node-\(index)-\(UUID().uuidString.lowercased())"), backupID: "b\(index)",
                          name: "node \(index)", transport: StatusNode(yields: reply.yields, refuses: reply.refuse))
        }
        let expected = Set(nodes.map(\.id))
        let refusing = nodes[3].id

        for _ in 0..<40 {
            var answers: [(NodeID, KeyStatusPoll.Outcome)] = []
            await KeyStatusPoll.run(nodes) { id, outcome in answers.append((id, outcome)) }
            #expect(answers.count == nodes.count)
            #expect(Set(answers.map(\.0)) == expected)
            for (id, outcome) in answers {
                switch outcome {
                case .success(let vaults): #expect(id != refusing && vaults.isEmpty)
                case .failure(let error): #expect(id == refusing && error == .denied("not allowed"))
                }
            }
        }
    }

    /// Worth: catches a poll that waits forever, or calls back, with no node to ask.
    @Test func noNodesNoAnswers() async {
        var count = 0
        await KeyStatusPoll.run([]) { _, _ in count += 1 }
        #expect(count == 0)
    }
}

/// A node answering `vault.keys.status` with no vaults after `yields` turns of the scheduler, or refusing it.
private struct StatusNode: NodeTransport {
    let yields: Int
    let refuses: Bool

    func send<R: WsRequest>(_ request: R.Type, payload: R.Payload) async throws(WsError) -> R.Response {
        for _ in 0 ..< yields { await Task.yield() }
        if refuses { throw .denied("not allowed") }
        guard let response = Ws.Vault.Keys.Status.Response(vaults: []) as? R.Response else {
            throw .error("unexpected \(R.command.rawValue)")
        }
        return response
    }
}
