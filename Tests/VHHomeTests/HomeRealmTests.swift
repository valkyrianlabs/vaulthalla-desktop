import Foundation
import Testing
import VHCloud
import VHContract
import VHCore
import VHFlow
import VHNodes
import VHVault
@testable import VHHome

/// Home's map from the app's models: what it draws, and above all what it must not. Nothing moves without a rate somebody
/// measured, and nothing looks well that isn't known to be.
@Suite struct HomeRealmTests {
    typealias Base = HomeDashboardTests
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let a = Base.a, b = Base.b

    static func file(_ direction: String, started: Int64 = 1_789_999_000) -> SyncMovingFile {
        .init(fileID: 1, path: "/a", bytes: 1000, direction: direction, state: "active", bytesDone: 10, bytesFetched: nil, bytesPerSecond: nil,
              startedAt: started, endedAt: nil, partsRetried: 0, error: nil, retry: nil)
    }

    static func round(speed: Int64?, failed: Int64 = 0, status: String = "running", active: [SyncMovingFile] = []) -> SyncRound {
        .init(run: "r", trigger: "schedule", scoped: false, phase: "transferring", status: status, reason: nil, startedAt: 1_789_990_000,
              endedAt: status == "running" ? nil : 1_789_999_000, total: .init(files: 10, bytes: 1000), done: .init(files: 4, bytes: 400),
              failed: .init(files: failed, bytes: failed), waiting: .init(files: 5, bytes: 500), bytesMoved: 400, removals: 0, removalsDone: 0,
              bytesPerSecond: speed, timeLeft: nil, active: active, activeHidden: 0, failures: [], next: [])
    }

    static func remote(_ bucket: String? = "archive", provider: String? = "AWS", access: String = "full", running: SyncRound? = nil,
                       last: SyncRound? = nil) -> SyncRemote {
        .init(remoteID: 1, name: "main", provider: provider, storageTier: "deep_archive", bucket: bucket, state: "active", access: access,
              running: running, last: last, next: .init(state: "scheduled", dueAt: nil, afterSeconds: nil))
    }

    static func sync(_ id: Int64, _ remotes: SyncRemote...) -> WsModel.SyncVaultProgress {
        .init(vaultID: id, vaultName: "V\(id)", wholeVault: true, namesHidden: false, remotes: remotes)
    }

    static func realm(_ servers: HomeRealm.Server..., local: HomeDashboard.Local? = nil) -> HomeRealm {
        HomeRealm(local: local, servers: servers, now: now)
    }

    static func link(_ realm: HomeRealm, from: String, to: String) -> FlowLink? { realm.whole.links.first { $0.from == from && $0.to == to } }

    // MARK: Movement

    /// Worth: the map's promise. An online server that reports health, vaults and sync, but no rate, stands still.
    @Test func nothingMovesWithoutAMeasuredRate() {
        let quiet = HomeRealm.Server(Base.server(Self.a, .online, health: "healthy", vaults: 3),
                                     sync: [Self.sync(0, Self.remote(running: Self.round(speed: nil)))], clock: .init())
        let realm = Self.realm(quiet, local: .init(vaults: [Base.vault("Work", .syncing, finder: true)]))
        #expect(realm.whole.links.count == 3)
        #expect(realm.whole.links.allSatisfy { $0.flows.isEmpty })
        #expect(realm.traffic.isEmpty)
    }

    @Test func thisMacsTransfersRunOnTheServersLink() {
        let server = HomeRealm.Server(Base.server(Self.a, .online, health: "healthy"), up: 41_000_000, down: 0)
        let realm = Self.realm(server)
        let link = Self.link(realm, from: "mac", to: "node|a")
        #expect(link?.flows == [.init(.uploading, bytesPerSecond: 41_000_000)])
        #expect(realm.cards["node|a"]?.facts.contains { $0.term == "From this Mac" && $0.value == "41 MB/s" } == true)
        #expect(HomeRealm.bytesPerSecond(of: server) == 41_000_000)
    }

    /// Worth: catches old figures shown as movement after a server went away.
    @Test func nothingOfAnOfflineServerMoves() {
        let realm = Self.realm(.init(Base.server(Self.a, .offline, health: "healthy", vaults: 1), up: 5, down: 5,
                                     sync: [Self.sync(0, Self.remote(running: Self.round(speed: 9, active: [Self.file("up")])))]))
        #expect(realm.whole.links.allSatisfy { $0.state == .down && $0.flows.isEmpty })
        #expect(realm.whole.nodes.first { $0.id == "node|a" }?.state == .offline)
        #expect(realm.whole.nodes.first { $0.kind == .vault }?.state == .offline)
        #expect(realm.trouble.isEmpty)
    }

    @Test(arguments: [(["up"], FlowLink.Activity.uploading), (["down", "down"], .downloading), (["up", "down"], .syncing), ([], .syncing)])
    func aRoundsWayIsWhatItsFilesSay(ways: [String], activity: FlowLink.Activity) {
        let realm = Self.realm(.init(Base.server(Self.a, .online, health: "healthy", vaults: 1),
                                     sync: [Self.sync(0, Self.remote(running: Self.round(speed: 52_000_000, active: ways.map { Self.file($0) })))]))
        #expect(realm.whole.links.last?.flows == [.init(activity, bytesPerSecond: 52_000_000)])
        #expect(realm.traffic.first?.from == "V0" && realm.traffic.first?.to == "archive")
    }

    // MARK: Trouble

    /// Worth: catches "All is well" beside a link the map shows as broken.
    @Test func aStalledOrFailedRoundIsTroubleInTheMapAndTheSentence() {
        let server = Base.server(Self.a, .online, health: "healthy", vaults: 2, conflicts: 0)
        let realm = Self.realm(.init(server, sync: [
            Self.sync(0, Self.remote("one", running: Self.round(speed: nil, active: [Self.file("up")]))),
            Self.sync(1, Self.remote("two", last: Self.round(speed: nil, failed: 3, status: "error")))]))
        let states = Dictionary(realm.whole.links.map { ($0.to, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(states["bucket||AWS|one"]?.state == .stalled && states["bucket||AWS|one"]?.waiting == 6)
        #expect(states["bucket||AWS|two"]?.state == .failing && states["bucket||AWS|two"]?.note == "3 files failed")
        #expect(realm.whole.nodes.filter { $0.kind == .vault }.allSatisfy { $0.state == .warning })
        let dashboard = HomeDashboard(local: nil, servers: [server])
        #expect(dashboard.glance.title == "All is well")
        let glance = dashboard.including(realm.trouble).glance
        #expect(glance.title == "2 things need attention" && glance.tone == .warn)
    }

    @Test func aServerStandsAsItReports() {
        func state(_ server: HomeDashboard.Server) -> FlowNode.State { HomeRealm.state(of: server) }
        #expect(state(Base.server(Self.a, .online, health: "healthy")) == .healthy)
        #expect(state(Base.server(Self.a, .online, health: "error", attention: [("x", "error")])) == .error)
        #expect(state(Base.server(Self.a, .online, health: "warning", attention: [("x", "warning")])) == .warning)
        // Not known is never well.
        #expect(state(Base.server(Self.a, .online)) == .unknown)
        #expect(state(Base.server(Self.a, .connecting)) == .unknown)
        #expect(state(Base.server(Self.a, .revoked)) == .error)
        #expect(state(Base.server(Self.a, .online, health: "healthy", needsPairingAgain: true)) == .error)
        var denied = Base.server(Self.a, .online)
        denied.member.digest.health = .denied
        #expect(state(denied) == .idle)
    }

    // MARK: Buckets and mirrors

    /// Worth: catches two servers' buckets that only share a name drawn as one, and one that is the same drawn twice.
    @Test func sharedBucketsAreOneOnlyWhereNamesAreUnique() {
        func servers(_ provider: String) -> HomeRealm {
            Self.realm(.init(Base.server(Self.a, .online, health: "healthy", vaults: 1), sync: [Self.sync(0, Self.remote(provider: provider))]),
                       .init(Base.server(Self.b, .online, health: "healthy", vaults: 1), sync: [Self.sync(0, Self.remote(provider: provider))]))
        }
        #expect(servers("Backblaze B2").whole.nodes.filter { $0.kind == .bucket }.count == 1)
        #expect(servers("MinIO").whole.nodes.filter { $0.kind == .bucket }.count == 2)
    }

    /// Worth: catches a mirror drawn twice because both servers list it, one that "moves" without a figure, and a stopped one unsaid.
    @Test func aMirrorIsOneStillLinkBetweenItsServers() {
        func row(_ role: MirrorRole, peer: String, _ state: MirrorState) -> MirroredVault {
            MirroredVault(vaultID: 1, vaultName: "V1", role: role, peer: .init(id: 1, nodeID: peer, name: peer, revoked: false), state: state,
                          pendingChanges: 4, linkUp: true)
        }
        func realm(_ state: MirrorState) -> HomeRealm {
            Self.realm(.init(Base.server(Self.b, .online, health: "healthy"), serverNodeID: "sb", mirrors: [row(.mirror, peer: "sa", state)]),
                       .init(Base.server(Self.a, .online, health: "healthy"), serverNodeID: "sa", mirrors: [row(.core, peer: "sb", state)]))
        }
        let live = realm(.live).whole.links.filter { $0.id.hasPrefix("mirror") }
        #expect(live.count == 1)
        #expect(live.first?.from == "node|a" && live.first?.flows.isEmpty == true && live.first?.waiting == 4 && live.first?.state == .connected)
        #expect(realm(.live).trouble.isEmpty)
        #expect(realm(.diverged).trouble.map(\.target) == [.mirrors(Self.b)])
    }

    // MARK: This Mac

    @Test func thisMacsVaultsReachTheirStorage() {
        let realm = Self.realm(local: .init(vaults: [Base.vault("Work", .upToDate, finder: true), Base.vault("Home", .upToDate, finder: true),
                                                     Base.vault("Lost", .keyMissing)]))
        #expect(realm.whole.nodes.filter { $0.kind == .bucket }.map(\.name) == ["Vaulthalla Cloud"])
        #expect(Self.link(realm, from: "mac|lost", to: "bucket|cloud")?.state == .failing)
        #expect(Self.link(realm, from: "mac|work", to: "bucket|cloud")?.state == .connected)
        #expect(realm.cards["mac|work"]?.target == .thisMacVaults)
    }

    /// Worth: catches the first run drawn as an empty window, and every node that can be selected having a card.
    @Test func thisMacAloneAndFoldedVaultsHaveCards() {
        let empty = Self.realm()
        #expect(empty.scene.nodes.map(\.id) == ["mac"])
        let full = Self.realm(.init(Base.server(Self.a, .online, health: "healthy", vaults: 30)))
        #expect(full.scene.nodes.count == 8)
        #expect(full.scene.nodes.allSatisfy { full.cards[$0.id] != nil })
        #expect(full.cards["node|a#more"]?.target == .vaults(Self.a))
    }
}

@Suite struct HomeGlanceTests {
    typealias Base = HomeDashboardTests

    @Test func wellIsSaidOnlyWhenKnown() {
        func title(_ servers: HomeDashboard.Server...) -> String { HomeDashboard(local: nil, servers: servers).glance.title }
        #expect(title(Base.server(Base.a, .online, health: "healthy")) == "All is well")
        #expect(title(Base.server(Base.a, .online, health: "healthy"), Base.server(Base.b, .online)) == "2 nodes online")
        var denied = Base.server(Base.b, .online)
        denied.member.digest.health = .denied
        #expect(title(Base.server(Base.a, .online, health: "healthy"), denied) == "Nothing needs attention")
        #expect(title(Base.server(Base.a, .connecting)).hasPrefix("Connecting"))
        #expect(title(Base.server(Base.a, .online, health: "healthy"), Base.server(Base.b, .offline)) == "1 thing needs attention")
        #expect(title(Base.server(Base.a, .online, health: "error", attention: [("x", "error"), ("y", "error")])) == "2 things need attention")
    }

    @Test func factsAreOnlyWhatWasReported() {
        let servers = [Base.server(Base.a, .online, health: "healthy", vaults: 3, conflicts: 0), Base.server(Base.b, .online)]
        #expect(HomeDashboard(local: nil, servers: servers).glance.facts == ["All 2 servers online", "3 vaults", "3 kB stored", "No open conflicts"])
        #expect(HomeDashboard(local: nil, servers: [Base.server(Base.a, .online)]).glance.facts == ["1 server online"])
    }

    @Test func keysThatNeedABackupAreAttention() {
        let dashboard = HomeDashboard(local: nil, servers: [Base.server(Base.a, .online, health: "healthy")], keysNeedingAttention: 2)
        #expect(dashboard.attention.map(\.target) == [.recoveryKeys])
    }

    @Test func theListIsTheDefaultWhereTheMapIsHardToUse() {
        func shown(_ width: Double, voice: Bool = false, motion: Bool = false, glass: Bool = false) -> HomePresentation {
            .automatic(width: width, voiceOver: voice, reduceMotion: motion, reduceTransparency: glass)
        }
        #expect(shown(900) == .map && shown(639) == .list && shown(900, voice: true) == .list)
        #expect(shown(900, motion: true) == .map && shown(900, motion: true, glass: true) == .list)
        #expect(HomePresentation.choice(picking: .list, automatic: .list) == nil)
        #expect(HomePresentation.choice(picking: .list, automatic: .map) == .list)
    }
}
