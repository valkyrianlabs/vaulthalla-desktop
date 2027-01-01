import Testing
@testable import VHHome

/// What the list of servers says about one beside its connection.
@Suite struct ServerStandingTests {
    private typealias T = HomeDashboardTests

    @Test func findingsAreCountedAndAbsenceIsOnlySaidWhenReported() {
        let warned = ServerStanding(T.server(T.a, .online, health: "warning", attention: [("x", "warning")]))
        #expect((warned.words, warned.tone) == ("1 warning", .warn))
        #expect(warned.asksForSomeone)
        let failing = ServerStanding(T.server(T.a, .online, health: "error", attention: [("x", "error"), ("y", "error"), ("z", "warning")]))
        #expect((failing.words, failing.tone) == ("2 errors", .danger))
        let well = ServerStanding(T.server(T.a, .online, health: "healthy"))
        #expect((well.words, well.tone) == ("No issues", .ok))
    }

    /// Worth: a green word for a server that said nothing.
    @Test func whatWasNotAnsweredIsNeverGood() {
        for server in [T.server(T.a, .online), T.server(T.a, .offline, health: "healthy"), T.server(T.a, .notPaired),
                       T.server(T.a, .online, health: "unavailable")] {
            #expect(ServerStanding(server) == ServerStanding(T.server(T.b, .connecting)))
            #expect(ServerStanding(server).words == nil)
        }
    }

    @Test func whatTheConnectionItselfNeedsComesFirst() {
        #expect(ServerStanding(T.server(T.a, .offline, needsPairingAgain: true)).words == "Pair again")
        #expect(ServerStanding(T.server(T.a, .revoked)).words == "Pair again")
        #expect(ServerStanding(T.server(T.a, .online, health: "healthy", incompatibility: "Too old")).words == "Needs an update")
    }
}
