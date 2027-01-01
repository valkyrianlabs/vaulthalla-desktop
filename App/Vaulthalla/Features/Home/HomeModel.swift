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
        let member = member ?? fleet.members.first { $0.id == node.id }
            ?? FleetSummary.Member(id: node.id, name: node.displayName, reachability: status(for: node).reachability,
                                   digest: pulse(for: node)?.digest ?? NodeDigest())
        let isOnline = status(for: node) == .online
        let feed = isOnline ? syncFeed(for: node.id) : nil
        let queries = isOnline ? liveQueries(for: node) : nil
        let stats = transferStats[node.id]
        var accessible: [NodeDigest.Storage.VaultRef] = []
        if member.digest.storage.value == nil, let queries {
            accessible = (queries.query(Ws.Storage.Vault.Accessible.List.self).value?.vaults ?? []).map { .init(id: $0.id, name: $0.name) }
        }
        return HomeRealm.Server(
            HomeDashboard.Server(member, needsPairingAgain: needsPairingAgain(node.id), incompatibility: incompatibility(for: node)?.message),
            serverNodeID: node.serverNodeID, up: stats?.throughputUp, down: stats?.throughputDown,
            sync: feed.map { Array($0.vaults.values).sorted { $0.vaultID < $1.vaultID } } ?? [], clock: feed?.clock ?? ServerClock(),
            mirrors: (queries?.query(Ws.Mirror.List.self).value?.vaults ?? []).map(MirroredVault.init),
            accessible: accessible, offlineReason: offlineReason(for: node.id))
    }

    private var homeLocal: HomeDashboard.Local? {
        thisMacVaults.map { desktop in
            HomeDashboard.Local(
                vaults: desktop.records.filter { $0.hold == .holding }.map { record in
                    let inFinder = desktop.inFinder.contains(record.uid)
                    let status = desktop.states[record.uid]
                    return HomeDashboard.LocalVault(
                        uid: record.uid, name: record.name,
                        storage: desktop.inOwnBucket(record.uid) || desktop.hasLeft(record.uid) ? .ownAccount : .managed,
                        recovery: !desktop.inOwnBucket(record.uid) ? .accountKey
                            : record.creationUnfinished ? .kitNotInStorageYet
                            : record.kitSavedIn == .onePassword ? .kitInOnePassword : .kitKeptByYou,
                        shownInFinder: inFinder, state: inFinder ? nil : status?.state,
                        unpublished: status?.unpublished ?? false, sentence: desktop.sentence(record.uid))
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

    /// The Vaults page with this vault selected.
    func showVault(_ vault: Int64, on id: NodeID) {
        vaultToShow = vault
        selectNode(id, section: .vaults)
    }

    private func pairFromHome(_ id: NodeID) {
        selectNode(id, section: .overview)
        if isCredentialOwner { presentPairing(for: id) }
    }
}

/// Keeps what only the map shows fresh while Home is on screen: each online server's mirrors, its sync where it doesn't push,
/// and the vaults this account may open where its figures are refused. Everything else is the fleet monitor's.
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
    }

    private struct OneNode: View {
        var node: Node
        var queries: NodeQueries

        @Environment(AppModel.self) private var model

        var body: some View {
            let mirrors = queries.query(Ws.Mirror.List.self)
            let storage = model.pulse(for: node)?.digest.storage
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
