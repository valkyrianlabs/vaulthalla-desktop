import Foundation
import Testing
import VHContract
import VHCore
import VHFlow
import VHNodes
@testable import VHHome

/// What Home's map shows once when it happens, from two looks at the same servers.
@Suite struct HomePulseTests {
    typealias Base = HomeDashboardTests
    typealias Facts = HomeRealmTests
    static let link: FlowLink.ID = "vault|a|0→bucket||AWS|archive#1"

    static func round(_ run: String, speed: Int64? = nil, status: String = "running", failed: Int64 = 0, files: Int64 = 10, _ direction: String = "up") -> SyncRound {
        var round = Facts.round(speed: speed, failed: failed, status: status, active: files == 0 ? [] : [Facts.file(direction)])
        (round.run, round.total.files) = (run, files)
        return round
    }

    static func look(_ reach: FleetSummary.Reachability = .online, health: String? = "healthy", findings: [(String, String)] = [],
                     running: SyncRound? = nil, last: SyncRound? = nil) -> HomeRealm {
        Facts.realm(.init(Base.server(Facts.a, reach, health: health, attention: findings.map { (code: $0.0, severity: $0.1) }, vaults: 1),
                          sync: [Facts.sync(0, Facts.remote(running: running, last: last))]))
    }

    /// What each look after the first says.
    static func events(_ looks: HomeRealm...) -> [[FlowEvent]] {
        var pulse = HomePulse()
        let all = looks.map { pulse.take($0) }
        #expect(all.first == [])
        return Array(all.dropFirst())
    }

    static func kinds(_ looks: [[FlowEvent]]) -> [[FlowEvent.Kind]] { looks.map { $0.map(\.kind) } }

    /// Worth: catches opening Home replaying everything that was already so, and a look without news saying something.
    @Test func howThingsStoodIsNoEvent() {
        let bad = Self.look(health: "error", findings: [("x", "error")], last: Self.round("r1", status: "error", failed: 2))
        #expect(Self.events(bad, bad) == [[]])
    }

    /// Worth: the promise that a sync's start and end show on its own link, the way its files go, and fall back to its server.
    @Test func aRoundStartsAndEndsOnItsLink() {
        let events = Self.events(Self.look(), Self.look(running: Self.round("r1", speed: 9, "down")), Self.look(running: Self.round("r1", speed: 5, "down")),
                                 Self.look(last: Self.round("r1", status: "success", "up")))
        let homes = ["vault|a|0", "node|a"]
        #expect(events == [[FlowEvent(.started, at: .link(Self.link), isInward: true, homes: homes)], [],
                           [FlowEvent(.finished, at: .link(Self.link), isInward: true, homes: homes)]])
    }

    /// Worth: servers sync every few minutes and mostly find nothing: catches a map that flashes for that all day.
    @Test func aRoundWithNothingToDoIsSilent() {
        let events = Self.events(Self.look(), Self.look(running: Self.round("r1", files: 0)), Self.look(last: Self.round("r1", status: "success", files: 0)),
                                 Self.look(running: Self.round("r2", files: 0)), Self.look(running: Self.round("r2", speed: 3, files: 4)))
        #expect(Self.kinds(events) == [[], [], [], [.started]])
    }

    @Test func aRoundThatFailsStallsOrWasTooShortToSee() {
        #expect(Self.kinds(Self.events(Self.look(running: Self.round("r1", speed: 9)), Self.look(last: Self.round("r1", status: "error", failed: 3)))) == [[.failed]])
        #expect(Self.kinds(Self.events(Self.look(running: Self.round("r1", speed: 9)), Self.look(running: Self.round("r1")))) == [[.stalled]])
        #expect(Self.kinds(Self.events(Self.look(), Self.look(last: Self.round("r7", status: "success")))) == [[.finished]])
        #expect(Self.kinds(Self.events(Self.look(running: Self.round("r1", speed: 9)), Self.look(last: Self.round("r1", status: "cancelled")))) == [[]])
    }

    /// Worth: catches one server's outage told as a dozen events, and its old rounds replayed when it is back.
    @Test func aServerGoesAndComesBackOnce() {
        let events = Self.events(Self.look(running: Self.round("r1", speed: 9)), Self.look(.offline), Self.look(.connecting, health: nil),
                                 Self.look(health: nil, last: Self.round("r1", status: "success")), Self.look(findings: [("x", "warning")]))
        #expect(Self.kinds(events) == [[.lost], [], [.found], []])
        #expect(Self.kinds(Self.events(Self.look(.connecting, health: nil), Self.look())) == [[]])
        #expect(Self.kinds(Self.events(Self.look(), Self.look(.revoked))) == [[.alarmed]])
    }

    @Test func findingsOpenGetWorseAndClear() {
        let warning = Self.look(health: "warning", findings: [("x", "warning")]), error = Self.look(health: "error", findings: [("x", "error")])
        let events = Self.events(Self.look(), warning, Self.look(health: nil), warning, error, warning, Self.look())
        #expect(Self.kinds(events) == [[.warned], [], [], [.alarmed], [], [.cleared]])
    }

    /// Worth: catches this Mac's vaults, which have no rounds, breaking or mending unsaid.
    @Test func aVaultOfThisMacFailsAndMends() {
        func look(_ problem: Bool) -> HomeRealm { Facts.realm(local: .init(vaults: [Base.vault("Work", problem ? .keyMissing : .upToDate)])) }
        #expect(Self.kinds(Self.events(look(false), look(true), look(false))) == [[.failed], [.cleared]])
    }
}

/// What the map takes from runs, files and Finder.
@Suite struct HomeTrafficTests {
    typealias Base = HomeDashboardTests
    typealias Facts = HomeRealmTests

    static func files(_ rates: [(String, Int64?)]) -> [SyncMovingFile] {
        rates.map { direction, rate in
            var file = Facts.file(direction)
            file.bytesPerSecond = rate
            return file
        }
    }

    /// Worth: catches a split nobody measured: both ways are told apart only when every file says how fast it goes.
    @Test func aRoundBothWaysIsSharedOutByItsFiles() {
        func flows(_ files: [SyncMovingFile], hidden: Int64 = 0) -> [FlowLink.Flow]? {
            var round = Facts.round(speed: 40, active: files)
            round.activeHidden = hidden
            return Facts.realm(.init(Base.server(Facts.a, .online, health: "healthy", vaults: 1), sync: [Facts.sync(0, Facts.remote(running: round))])).whole.links.last?.flows
        }
        let both = Self.files([("up", 10), ("down", 20), ("up", 0), ("down", 10)])
        #expect(flows(both) == [.init(.uploading, bytesPerSecond: 10), .init(.downloading, bytesPerSecond: 30)])
        #expect(flows(both, hidden: 1) == [.init(.syncing, bytesPerSecond: 40)])
        #expect(flows(Self.files([("up", 10), ("down", nil)])) == [.init(.syncing, bytesPerSecond: 40)])
    }

    static func run(_ id: Int64, hoursAgo: Int64, up: Int64, down: Int64 = 0, remote: Int64 = 1) -> WsModel.SyncRun {
        let at = Int64(Facts.now.timeIntervalSince1970) - hoursAgo * 3600
        return .init(id: id, runUUID: "\(id)", remoteID: remote, status: "success", trigger: "schedule", retryAttempt: 0, startedAt: at, endedAt: at + 60,
                     numOpsTotal: 1, numFailedOps: 0, numConflicts: 0, bytesUp: up, bytesDown: down)
    }

    /// Worth: catches recorded runs drawn as movement, yesterday's counted as today's, and a day claimed from half a day's page.
    @Test func whatRunsCarriedIsSaidAndNeverMoves() {
        func realm(_ runs: [WsModel.SyncRun], more: Int64? = nil) -> HomeRealm {
            var history = SyncRunHistory()
            history.take(newest: .init(vaultID: 0, runs: runs, limit: 30, nextBefore: more))
            return Facts.realm(.init(Base.server(Facts.a, .online, health: "healthy", vaults: 1), sync: [Facts.sync(0, Facts.remote())], runs: [0: history]))
        }
        let runs = [Self.run(3, hoursAgo: 1, up: 2_000_000_000, down: 500_000_000), Self.run(2, hoursAgo: 5, up: 7, remote: 9), Self.run(1, hoursAgo: 30, up: 9_000)]
        let day = realm(runs)
        #expect(day.whole.links.last?.carried == 2_500_000_000)
        #expect(day.whole.links.allSatisfy { $0.flows.isEmpty })
        #expect(day.cards["vault|a|0"]?.facts.last == .init(term: "Last 24 hours", value: "2 GB up, 500 MB down"))
        #expect(realm(Array(runs.prefix(2)), more: 2).cards["vault|a|0"]?.facts.last?.term == "Last 2 syncs")
    }

    @Test func findersTransfersMoveAVaultOfThisMac() {
        var vault = Base.vault("Work", nil, finder: true)
        vault.up = 4_800_000
        let realm = Facts.realm(local: .init(vaults: [vault]))
        #expect(Facts.link(realm, from: "mac|work", to: "bucket|cloud")?.flows == [.init(.uploading, bytesPerSecond: 4_800_000)])
        #expect(realm.traffic.first?.words == "Uploading 4.8 MB/s")
    }

    /// Worth: macOS's counter starts over, stands still and begins in the middle of things: none of that may look like speed.
    @Test func aCounterIsMeasuredNotBelieved() {
        var meter = RateMeter()
        func take(_ counts: [Int64?], from: Double) -> [Double?] { counts.enumerated().map { meter.take($1, at: from + Double($0)) } }
        #expect(take([5_000_000, 5_000_100, 5_000_200], from: 0) == [nil, 100, 100])
        #expect(take([50, 150], from: 3) == [nil, 100])                                      // started over
        #expect(take([150, 150, 150, 150, 150], from: 5).last! == nil)                       // stands still
        #expect(take([1_150], from: 20) == [nil] || meter.take(2_150, at: 21)! <= 2_000)     // after a pause
        #expect(take([nil, 900], from: 30) == [nil, nil])
    }
}
