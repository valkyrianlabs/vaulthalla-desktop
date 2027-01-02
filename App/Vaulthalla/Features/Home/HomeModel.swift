import FileProvider
import SwiftUI
import VHContract
import VHCore
import VHFinder
import VHHome
import VHNodes
import VHReplica
import VHTransport
import VHVault

/// What Home shows, from what the app already holds, and where its parts open. The rules are ``HomeDashboard``'s and
/// ``HomeRealm``'s.
extension AppModel {
    struct Home {
        var dashboard: HomeDashboard
        var realm: HomeRealm
    }

    /// The nodes as the menu bar judges them, what moves through each, and this Mac's vaults while Desktop-held vaults are
    /// on (``thisMacVaults``; nil otherwise, and Home then says nothing about them).
    func home(now: Date) -> Home {
        #if DEBUG
        if let scene = HomePreviewData.scene { return scene.home(now: now) }
        #endif
        let servers = homeServers, local = homeLocal
        let realm = HomeRealm(local: local, servers: servers, now: now)
        let dashboard = HomeDashboard(local: local, servers: servers.map(\.server), muted: preferences.muted,
                                      settingUpLocalServer: settingUpLocalNode,
                                      keysNeedingAttention: recoveryKeys.attentionCount())
        return Home(dashboard: dashboard.including(realm.trouble), realm: realm)
    }

    private var homeServers: [HomeRealm.Server] {
        let members = fleet.members
        return nodes.enumerated().map { index, node in
            homeServer(node, member: index < members.count && members[index].id == node.id ? members[index] : nil)
        }
    }

    /// One server as Home's map and its own pages' header see it.
    func homeServer(_ node: Node, member: FleetSummary.Member? = nil) -> HomeRealm.Server {
        let member = member ?? fleetMember(node)
        let isOnline = status(for: node) == .online
        let feed = isOnline ? syncFeed(for: node.id) : nil
        let queries = isOnline ? liveQueries(for: node) : nil
        let stats = transferStats[node.id], finder = FinderTraffic.shared.rates(of: node.id)
        var accessible: [NodeDigest.Storage.VaultRef] = []
        if member.digest.storage.value == nil, let queries {
            accessible = (queries.query(Ws.Storage.Vault.Accessible.List.self).value?.vaults ?? []).map { .init(id: $0.id, name: $0.name) }
        }
        let sync = feed.map { Array($0.vaults.values).sorted { $0.vaultID < $1.vaultID } } ?? []
        var runs: [Int64: SyncRunHistory] = [:]
        if let queries, queries.supports(capability: .healthDrilldown) == .yes {
            for vault in HomeFreshness.told(sync) {
                guard let page = queries.query(Ws.Stats.Vault.Sync.Runs.self, SyncRunHistory.request(vault: vault)).value else { continue }
                runs[vault, default: SyncRunHistory()].take(newest: page.stats)
            }
        }
        return HomeRealm.Server(
            HomeDashboard.Server(member, needsPairingAgain: needsPairingAgain(node.id), incompatibility: incompatibility(for: node)?.message),
            serverNodeID: node.serverNodeID, up: FinderTraffic.sum(stats?.throughputUp, finder.up), down: FinderTraffic.sum(stats?.throughputDown, finder.down),
            sync: sync, clock: feed?.clock ?? ServerClock(),
            mirrors: (queries?.query(Ws.Mirror.List.self).value?.vaults ?? []).map(MirroredVault.init),
            accessible: accessible, offlineReason: offlineReason(for: node.id), runs: runs)
    }

    private func fleetMember(_ node: Node) -> FleetSummary.Member {
        fleet.members.first { $0.id == node.id }
            ?? FleetSummary.Member(id: node.id, name: node.displayName, reachability: status(for: node).reachability,
                                   digest: pulse(for: node)?.digest ?? NodeDigest())
    }

    /// What the sidebar and the switcher say about a server beside its connection.
    func standing(of node: Node) -> ServerStanding {
        ServerStanding(HomeDashboard.Server(fleetMember(node), needsPairingAgain: needsPairingAgain(node.id),
                                            incompatibility: incompatibility(for: node)?.message))
    }

    /// "Online, 1 warning".
    func spokenStanding(of node: Node) -> String {
        [status(for: node).label, standing(of: node).words].compactMap(\.self).joined(separator: ", ")
    }

    private var homeLocal: HomeDashboard.Local? {
        thisMacVaults.map { desktop in
            HomeDashboard.Local(
                vaults: desktop.records.filter { $0.hold == .holding }.map { record in
                    let inFinder = desktop.inFinder.contains(record.uid)
                    let status = desktop.states[record.uid]
                    let moves = inFinder ? FinderTraffic.shared.rates(ofLocalVault: record.uid) : (nil, nil)
                    return HomeDashboard.LocalVault(
                        uid: record.uid, name: record.name,
                        storage: desktop.inOwnBucket(record.uid) || desktop.hasLeft(record.uid) ? .ownAccount : .managed,
                        recovery: !desktop.inOwnBucket(record.uid) ? .accountKey
                            : record.creationUnfinished ? .kitNotInStorageYet
                            : record.kitSavedIn == .onePassword ? .kitInOnePassword : .kitKeptByYou,
                        shownInFinder: inFinder, state: inFinder ? nil : status?.state,
                        unpublished: status?.unpublished ?? false, sentence: desktop.sentence(record.uid),
                        up: moves.0, down: moves.1)
                },
                waitingToSync: desktop.adoptable.count, problem: desktop.problem)
        }
    }

    // MARK: Opening

    func follow(_ target: HomeDashboard.Attention.Target) {
        switch target {
        case .thisMacVaults: showThisMacVaults()
        case .cloudStorage: showCloud(.storage)
        case .node(let id): selectNode(id)
        case .pair(let id): pairFromHome(id)
        case .finding(let id, let alert): open(alert, on: id)
        case .recoveryKeys: showAllRecoveryKeys()
        case .sync(let id): selectNode(id, section: .sync)
        case .mirrors(let id): selectNode(id, section: .mirroredVaults)
        }
    }

    func open(_ target: HomeRealm.Target) {
        switch target {
        case .thisMacVaults: thisMacVaults == nil ? showHome() : showThisMacVaults()
        case .server(let id): selectNode(id)
        case .pair(let id): pairFromHome(id)
        case .vaults(let id): selectNode(id, section: .vaults)
        case .sync(let id): selectNode(id, section: .sync)
        case .vault(let id, let vault):
            guard let node = node(withID: id) else { return }
            guard let domain = VaultDomainID(nodeID: id, vaultID: vault) else { return selectNode(id, section: .files) }
            // One it may only manage has no files to show; where that isn't known yet, Files finds out and goes on there.
            let known = liveQueries(for: node)?.query(Ws.Storage.Vault.Accessible.List.self).value?.vaults
            if known?.first(where: { $0.id == vault }).map({ VaultChoice($0).access == .manageOnly }) == true { return showVault(vault, on: id) }
            selectNode(id, section: .files)
            FilesWorkspaces.workspace(for: node, model: self).follow(FilesLink(vault: domain, folder: .root))
        }
    }

    /// The vault's own page.
    func showVault(_ vault: Int64, on id: NodeID) {
        openVaultPage(vault, on: id)
    }

    private func pairFromHome(_ id: NodeID) {
        selectNode(id, section: .overview)
        if isCredentialOwner { presentPairing(for: id) }
    }
}

/// What Finder moves for each vault, measured while Home is on screen: its transfers run in the File Provider extension, and
/// macOS tells the app how many bytes of them are through (``RateMeter``).
@MainActor
@Observable
final class FinderTraffic {
    static let shared = FinderTraffic()

    private struct Meters { var up = RateMeter(), down = RateMeter() }
    private struct Rates: Equatable { var up: Double?, down: Double? }
    private struct Source { var up: Progress, down: Progress }

    private var byDomain: [String: Rates] = [:]
    @ObservationIgnored private var meters: [String: Meters] = [:]
    @ObservationIgnored private var sources: [String: Source] = [:]

    static func sum(_ a: Double?, _ b: Double?) -> Double? { a == nil && b == nil ? nil : (a ?? 0) + (b ?? 0) }

    func rates(of node: NodeID) -> (up: Double?, down: Double?) {
        byDomain.reduce(into: (nil, nil)) { sum, one in
            guard VaultDomainID(identifier: one.key)?.nodeID == node else { return }
            sum = (Self.sum(sum.0, one.value.up), Self.sum(sum.1, one.value.down))
        }
    }

    func rates(ofLocalVault uid: String) -> (up: Double?, down: Double?) {
        let rates = byDomain.first { DesktopVaultDomainID(identifier: $0.key)?.vaultUid == uid }?.value
        return (rates?.up, rates?.down)
    }

    /// Looks once a second until the calling task ends; then nothing is known to move.
    func observe() async {
        defer { (byDomain, meters, sources) = ([:], [:], [:]) }
        var round = 0
        while !Task.isCancelled {
            if round % 30 == 0 { await findDomains() }
            round += 1
            look(at: ProcessInfo.processInfo.systemUptime)
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    private func findDomains() async {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        let there = Set(domains.map(\.identifier.rawValue))
        sources = sources.filter { there.contains($0.key) }
        meters = meters.filter { there.contains($0.key) }
        for domain in domains where sources[domain.identifier.rawValue] == nil {
            guard let manager = NSFileProviderManager(for: domain) else { continue }
            sources[domain.identifier.rawValue] = Source(up: manager.globalProgress(for: .uploading), down: manager.globalProgress(for: .downloading))
        }
    }

    private func look(at time: Double) {
        /// Finished or never begun: nothing is under way.
        func bytes(_ progress: Progress) -> Int64? { progress.isFinished || progress.isIndeterminate ? nil : progress.completedUnitCount }
        var now: [String: Rates] = [:]
        for (id, source) in sources {
            var meter = meters[id] ?? Meters()
            let rates = Rates(up: meter.up.take(bytes(source.up), at: time), down: meter.down.take(bytes(source.down), at: time))
            meters[id] = meter
            if rates != Rates() { now[id] = rates }
        }
        if now != byDomain { byDomain = now }   // unchanged, Home isn't drawn again
    }
}

/// Keeps what only the map shows fresh while Home is on screen: each online server's mirrors, its sync where it doesn't push,
/// what its vaults' last runs carried, what Finder moves, and the vaults this account may open where its figures are refused.
/// Everything else is the fleet monitor's.
struct HomeFreshness: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ForEach(model.nodes) { node in
            if model.status(for: node) == .online, let queries = model.liveQueries(for: node) {
                OneNode(node: node, queries: queries)
            }
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        .background { Color.clear.task { await FinderTraffic.shared.observe() } }
    }

    /// The vaults whose recorded runs the map asks for: those that sync, as many as one look at a server may cost.
    static func told(_ sync: [WsModel.SyncVaultProgress]) -> [Int64] { Array(sync.filter { !$0.remotes.isEmpty }.map(\.vaultID).sorted().prefix(12)) }

    private struct OneNode: View {
        var node: Node
        var queries: NodeQueries

        @Environment(AppModel.self) private var model

        var body: some View {
            let mirrors = queries.query(Ws.Mirror.List.self)
            let storage = model.pulse(for: node)?.digest.storage
            ForEach(queries.supports(capability: .healthDrilldown) == .yes ? HomeFreshness.told(model.syncFeed(for: node.id)?.ordered ?? []) : [], id: \.self) { vault in
                OneVault(runs: queries.query(Ws.Stats.Vault.Sync.Runs.self, SyncRunHistory.request(vault: vault)))
            }
            Color.clear
                .task { await model.syncFeed(for: node.id)?.observe() }
                .task(id: Self.isRefused(mirrors.error) || queries.supports(command: .mirrorList) == .no) {
                    // Only super admins may list mirrors: a refusal is the answer, not something to ask again.
                    guard !Self.isRefused(mirrors.error), queries.supports(command: .mirrorList) != .no else { return }
                    await mirrors.observe(polling: .seconds(30))
                }
                .task(id: storage.map { $0 == .denied || $0 == .unsupported }) {
                    guard storage == .denied || storage == .unsupported else { return }
                    await queries.query(Ws.Storage.Vault.Accessible.List.self).observe(polling: .seconds(60))
                }
        }

        /// A run is recorded when it ends, and the feed asks for them again then: now and then is enough besides.
        private struct OneVault: View {
            var runs: NodeQuery<Ws.Stats.Vault.Sync.Runs>

            var body: some View {
                Color.clear.task(id: OneNode.isRefused(runs.error)) {
                    guard !OneNode.isRefused(runs.error) else { return }
                    await runs.observe(polling: .seconds(300))
                }
            }
        }

        private static func isRefused(_ error: WsError?) -> Bool {
            guard let error else { return false }
            if case .denied = error { return true }
            return error.isUnknownCommand
        }
    }
}

extension HomeDashboard.Tone {
    var status: StatusTone {
        switch self {
        case .danger: .danger
        case .warn: .warn
        case .info: .info
        case .ok: .ok
        case .neutral: .unknown
        }
    }

    var symbol: String {
        switch self {
        case .danger: "xmark.octagon"
        case .warn: "exclamationmark.triangle"
        case .info: "info.circle"
        case .ok: "checkmark.circle"
        case .neutral: "circle"
        }
    }
}
