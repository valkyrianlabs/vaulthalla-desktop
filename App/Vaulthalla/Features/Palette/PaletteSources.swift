import SwiftUI
import VHContract
import VHCore
import VHHome
import VHNodes

/// What the app holds, as the palette takes it, and where its choices lead. Every read is of what was answered already
/// (``PaletteFreshness`` keeps it so).
extension AppModel {
    func paletteSource() -> PaletteSource {
        var source = PaletteSource(servers: nodes.map(paletteServer))
        if let desktop = thisMacVaults {
            source.local = .init(vaults: desktop.held.map { .init(uid: $0.uid, name: $0.name, isBrowsable: desktop.browsable($0.uid)) },
                                 hasRoles: thisMacAIApps != nil, isCreating: desktop.creating != nil)
        }
        source.attention = home(now: .now).dashboard.attention
        if cloud != nil { source.cloud = CloudSection.allCases.map { .init(id: $0.rawValue, name: $0.title) } }
        source.titles = Dictionary(uniqueKeysWithValues: NodeSection.allCases.map { ($0, $0.title) })
        source.openable = Set((source.servers.flatMap(\.findings) + source.attention.compactMap {
            if case .finding(_, let alert) = $0.target { alert } else { nil }
        }).flatMap(\.openableRemedies).compactMap(\.href))
        source.isSensitiveShut = !lock.sensitiveViewsOpen
        source.canLock = lock.canLock
        source.canRefresh = canRefreshVisible
        source.canCheckForUpdates = Updates.shared.updater.canCheckForUpdates
        source.isSidebarHidden = columnVisibility == .detailOnly
        #if DEBUG
        PalettePreview.change(&source)
        #endif
        return source
    }

    private func paletteServer(_ node: Node) -> PaletteSource.Server {
        let status = status(for: node)
        var server = PaletteSource.Server(id: node.id, name: node.displayName, host: node.endpoint.host)
        server.standing = switch status {
        case _ where incompatibility(for: node) != nil: .incompatible
        case _ where needsPairingAgain(node.id): .unpaired(again: true)
        case .online: .online
        case .notPaired: .unpaired(again: false)
        case .revoked: .unpaired(again: true)
        case .connecting, .offline: .away(status.label)
        }
        server.sections = sections(for: node)
        guard let queries = liveQueries(for: node) else { return server }

        let user = PairingOffer.session(queries).value?.user, actor = user.map(AccessActor.init)
        server.actor = actor.map { .init(isSuperAdmin: $0.isSuperAdmin, granted: $0.granted) }
        // Said on its own besides the role's permissions.
        if user?.adminRole.s3Gateway.view == true { server.actor?.granted.insert("admin.s3_gateway.view") }
        let lists = PaletteLists(queries, actor, people: lock.sensitiveViewsOpen)
        let managed = lists.vaults.value?.vaults ?? []
        let open = lists.accessible.value?.vaults.map(VaultChoice.init)
        server.vaults = managed.map { vault in
            .init(id: vault.id, name: vault.name, about: vault.description, hasFiles: open?.first { $0.id == vault.id }?.canOpen ?? (open == nil),
                  buckets: (vault.hasSeveralBuckets ? vault.remotes ?? [] : []).filter { $0.bucketState != .paused }.map { .init(id: $0.id, name: $0.bucket) })
        } + (open ?? []).filter { choice in choice.canOpen && !managed.contains { $0.id == choice.id } }.map {
            .init(id: $0.id, name: $0.name, about: $0.owner ?? "", hasPage: false)
        }
        server.people = (lists.users?.value?.users ?? []).filter { !$0.isRemote && !$0.systemOnly }.map {
            .init(id: $0.id, name: $0.displayName, about: $0.email ?? "", words: $0.name)
        }
        server.groups = (lists.groups?.value?.groups ?? []).map { .init(id: $0.id, name: $0.name, about: $0.description ?? "") }
        let names = Dictionary(server.vaults.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        server.shares = (lists.shares.value?.shares ?? []).filter { $0.revokedAt == nil }.map {
            .init(id: $0.id, name: ShareRow.title(of: $0), about: names[$0.vaultID] ?? "", words: $0.rootPath)
        }
        let policy = SharingPolicy(lists.policy.value?.policy.sharing)
        server.makesLinks = policy.loaded ? !policy.modes.isEmpty : nil
        if let alerts = pulse(for: node)?.digest.health.value?.alerts { server.findings = alerts }
        // What the Overview calls them, where its findings were read.
        if let read = lists.findings?.value {
            server.findingNames = Dictionary(HealthFindings(read).findings.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        }
        if let trends = lists.trends { server.trends = TrendCharts.palette(trends) }
        server.hasVaultTrends = queries.supports(command: .statsVaultTrends) == .yes
        if case .available = PairingOffer.availability(node: node, status: status, queries: queries) { server.pairsDevices = true }
        server.linksServers = queries.supports(command: .peerList) == .yes
        server.hasSetupGuide = lists.guide?.value != nil
        server.hasKeysToBackUp = recoveryKeys.run?.isRunning != true && recoveryKeys.rows(for: [node]).contains(where: \.wantsSync)
        return server
    }

    /// Where the window is, as the palette names places.
    var paletteHere: PaletteHere {
        let node = showsAllNodes ? nil : selectedNodeID
        let place: String? = switch nodePage {
        case .allNodes:
            switch allNodesPage {
            case .home: "page|home"
            case .overview: "page|nodes"
            case .recoveryKeys: "page|keys"
            case .cloud: "cloud|\(cloudSection.rawValue)"
            case .thisMacVaults: "page|thisMac"
            }
        case .unavailable: nil
        case .section(let section):
            selectedNodeID.flatMap { id in
                switch section {
                // Which of its tabs shows is the page's own.
                case .access: nil
                case .overview where healthPage != .summary: "health|\(healthPage.rawValue)|\(id.rawValue)"
                case .vaults where vaultPage?.node == id: "vault|\(vaultPage?.vaultID ?? 0)|\(id.rawValue)"
                default: "page|\(section.rawValue)|\(id.rawValue)"
                }
            }
        }
        return PaletteHere(node: node, place: place)
    }

    // MARK: Following a choice

    /// Goes where an entry leads, through the same calls as the buttons and menu items it stands for.
    func follow(_ target: PaletteTarget) {
        switch target {
        case .home: showHome()
        case .allNodes: showAllNodes()
        case .allRecoveryKeys: showAllRecoveryKeys()
        case .thisMac: showThisMacVaults()
        case .cloud(let name): if let section = CloudSection(rawValue: name) { showCloud(section) }
        case .server(let id): selectNode(id)
        case .page(let id, let section):
            // The page itself, not what it last had open.
            switch section {
            case .overview: (healthPage, healthTarget, inspectedFinding) = (.summary, nil, nil)
            case .vaults: (vaultPage, inspectedFinding) = (nil, nil)
            case .mirroredVaults: mirrorFocus = nil
            default: break
            }
            selectNode(id, section: section)
        case .health(let id, let name):
            selectNode(id, section: .overview)
            if let page = HealthPage(rawValue: name) { openHealth(page) }
        case .access(let id, _), .person(let id, _), .group(let id, _): ask(target, on: id, .access)
        case .share(let id, _): ask(target, on: id, .shares)
        case .vault(let id, let vault): openVaultPage(vault, on: id)
        case .files(let id, let vault): open(.vault(id, vault))
        case .vaultTrends(let id, let vault):
            UserDefaults.standard.set(true, forKey: "vaultTrendsOpen")
            palette.call = target
            openVaultPage(vault, on: id)
        case .trend(let id, let key):
            selectNode(id, section: .overview)
            openHealth(.activity, anchor: .trends, metricKey: key)
        case .finding(let id, let key):
            (healthPage, healthTarget) = (.summary, nil)
            selectNode(id, section: .overview)
            inspect(key, on: id)
        case .remedy(let id, let href):
            let alerts = node(withID: id).flatMap(pulse(for:))?.digest.health.value?.alerts ?? []
            for alert in alerts {
                if let remedy = alert.openableRemedies.first(where: { $0.href == href }) { return open(remedy, of: alert, on: id) }
            }
        case .attention(let target): follow(target)
        case .browseLocal:
            palette.call = target
            showThisMacVaults()
        case .settings(let pane):
            palette.settingsPane = SettingsPane(rawValue: pane.rawValue)
            palette.openSettings()
        case .run(let action): run(action, as: target)
        }
    }

    /// Opens a page and leaves it to the page to do the rest.
    private func ask(_ target: PaletteTarget, on id: NodeID, _ section: NodeSection) {
        palette.call = target
        if section == .vaults { vaultPage = nil }
        selectNode(id, section: section)
    }

    private func run(_ action: PaletteAction, as target: PaletteTarget) {
        switch action {
        case .addNode: presentAddNode()
        case .openSettings: palette.openSettings()
        case .lock: lock.lock(.command)
        case .checkForUpdates: Updates.shared.updater.checkForUpdates()
        case .refresh: refreshVisible()
        case .toggleSidebar: toggleSidebar()
        case .reportProblem: reportRequest = ReportRequest(origin: selectedNodeID.map { .node($0) } ?? .general)
        case .unlockSensitive: Task { if await lock.unlockSensitiveViews() { palette.open() } }
        case .linkServers, .acceptLink:
            palette.call = target
            showAllNodes()
        case .newLocalVault, .recoverLocalVault, .localRoles:
            palette.call = target
            showThisMacVaults()
        case .pair(let id):
            selectNode(id, section: .overview)
            presentPairing(for: id)
        case .retryConnection(let id):
            selectNode(id, section: .overview)
            testConnection(for: id)
        case .setupGuide(let id):
            selectNode(id, section: .overview)
            setupGuideNode = id
        case .newVault(let id): ask(target, on: id, .vaults)
        case .newShare(let id): ask(target, on: id, .shares)
        case .newLockbox(let id): ask(target, on: id, .lockboxes)
        case .newUser(let id), .newGroup(let id), .newAdminRole(let id), .newVaultRole(let id): ask(target, on: id, .access)
        case .addCredential(let id): ask(target, on: id, .credentials)
        case .pairDevice(let id): ask(target, on: id, .devices)
        case .backUpKeys(let id): ask(target, on: id, .recoveryKeys)
        // Done in the palette itself (``PaletteController/choose(_:second:)``).
        case .syncBucket: break
        }
    }
}

/// The reads the palette's entries come from: the ones the pages show, and only those the account may make. People and groups
/// are read only while the pages that show them are open to whoever sits there (`people`): behind their gate nothing asks for them.
struct PaletteLists {
    var queries: NodeQueries
    var vaults: NodeQuery<Ws.Storage.Vault.List>
    var accessible: NodeQuery<Ws.Storage.Vault.Accessible.List>
    var shares: NodeQuery<Ws.Share.Link.List>
    var policy: NodeQuery<Ws.Settings.Policy.Get>
    var devices: NodeQuery<Ws.Device.List>
    var users: NodeQuery<Ws.Auth.Users.List>?
    var groups: NodeQuery<Ws.Groups.List>?
    var guide: NodeQuery<Ws.Setup.Guide.Get>?
    /// What the findings are called.
    var findings: NodeQuery<HealthFindingsRead>?
    /// The last day's, which the Overview asks for too.
    var trends: NodeQuery<Ws.Stats.System.Trends>?

    init(_ queries: NodeQueries, _ actor: AccessActor?, people: Bool) {
        self.queries = queries
        vaults = queries.query(Ws.Storage.Vault.List.self)
        accessible = queries.query(Ws.Storage.Vault.Accessible.List.self)
        shares = queries.query(Ws.Share.Link.List.self, .mine)
        policy = queries.query(Ws.Settings.Policy.Get.self)
        devices = PairingOffer.devices(queries)
        if people, actor?.hasAny(AccessRules.viewUsers) == true { users = queries.query(Ws.Auth.Users.List.self) }
        if people, actor?.has("admin.identities.groups.view") == true { groups = queries.query(Ws.Groups.List.self) }
        if actor?.isSuperAdmin == true, queries.supports(capability: .setupGuide) == .yes { guide = queries.query(Ws.Setup.Guide.Get.self, .init()) }
        if actor?.has("admin.stats.view") == true {
            trends = HealthReading.trends(queries)
            if queries.hasHealthFindings { findings = queries.healthFindings(includeCatalog: true) }
        }
    }
}

/// Keeps what the palette lists at hand while the window is open, so that ⌘K answers at once and typing asks nobody: each list once
/// per connection and again when something changed it, and anew when the palette opens on one that is older than a minute.
struct PaletteFreshness: View {
    @Environment(AppModel.self) private var model
    /// The pages load first.
    @State private var isSettled = false

    var body: some View {
        Group {
            if isSettled || model.palette.isOpen {
                ForEach(model.nodes) { node in
                    if model.status(for: node) == .online, let queries = model.liveQueries(for: node) {
                        OneServer(queries: queries, people: model.lock.sensitiveViewsOpen)
                    }
                }
            }
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        .background {
            Color.clear.task {
                try? await Task.sleep(for: .seconds(2))
                isSettled = true
                model.palette.prepare()
            }
        }
    }

    private struct OneServer: View {
        var queries: NodeQueries
        /// Whether the pages of people and groups are open: shut, their lists aren't read.
        var people: Bool

        var body: some View {
            let session = PairingOffer.session(queries)
            let lists = PaletteLists(queries, session.value?.user.map(AccessActor.init), people: people)
            ZStack {
                Kept(query: session)
                Kept(query: lists.vaults)
                Kept(query: lists.accessible)
                Kept(query: lists.shares)
                Kept(query: lists.policy)
                Kept(query: lists.devices)
                if let users = lists.users { Kept(query: users) }
                if let groups = lists.groups { Kept(query: groups) }
                if let findings = lists.findings { Kept(query: findings) }
                if let guide = lists.guide { Kept(query: guide) }
                // A large answer that changes every few minutes: only when somebody opens the palette.
                if let trends = lists.trends { Kept(query: trends, after: 300, isQuiet: true) }
            }
        }
    }

    private struct Kept<R: WsRequest>: View {
        var query: NodeQuery<R>
        var after: TimeInterval = 60
        /// Asked for by an open palette only.
        var isQuiet = false

        @Environment(AppModel.self) private var model

        var body: some View {
            if isQuiet {
                Color.clear.onChange(of: model.palette.isOpen, initial: true) { refresh() }
            } else {
                Color.clear.observing(query).onChange(of: model.palette.isOpen) { refresh() }
            }
        }

        private func refresh() {
            guard model.palette.isOpen, query.updatedAt.map({ Date.now.timeIntervalSince($0) > after }) ?? (query.error == nil) else { return }
            Task { await query.refresh() }
        }
    }
}

// MARK: - What a page is asked to do

extension View {
    /// A page's side of a choice made in the palette: `run` gets what was asked for and answers whether that was its own.
    func answersPalette(when isReady: Bool = true, _ run: @escaping (PaletteTarget) -> Bool) -> some View {
        modifier(PaletteAnswer(isReady: isReady, run: run))
    }
}

private struct PaletteAnswer: ViewModifier {
    var isReady: Bool
    var run: (PaletteTarget) -> Bool

    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.onChange(of: isReady ? model.palette.call : nil, initial: true) { _, call in
            if let call, run(call) { model.palette.call = nil }
        }
    }
}

extension DevicePairingApproval.Availability {
    /// Whose devices can be paired, when they can.
    var account: DevicePairingApproval.Account? { if case .available(let account) = self { account } else { nil } }
}

extension TrendCharts {
    /// Every chart the server recorded something for, with its latest value, and each series that has no chart. Before the server
    /// answered, the charts by name.
    static func palette(_ query: NodeQuery<Ws.Stats.System.Trends>) -> [PaletteSource.Trend] {
        guard let stats = query.value?.stats else {
            return query.error == nil ? charts.filter { $0.keys != ["operations_failed_24h"] }.map { .init(key: $0.keys[0], title: $0.title) } : []
        }
        let recorded = recorded(in: stats)
        let charted = Set(recorded.flatMap(\.series).map(\.key)).union(["operations_failed_24h"])
        return recorded.map { title, series in
            .init(key: series[0].key, title: title, now: now(series[0]), words: series.map(\.label).joined(separator: " "))
        } + stats.series.filter { !charted.contains($0.key) && !$0.points.isEmpty }.map(HealthTrend.init).map {
            .init(key: $0.key, title: $0.label, now: now($0))
        }
    }

    private static func now(_ trend: HealthTrend) -> String? {
        if trend.isCount {
            let all = trend.points.reduce(0) { $0 + $1.value }
            return "\(HealthTrend.format(all, unit: trend.unit)) in 24 hours"
        }
        return trend.points.last.map { HealthTrend.format($0.value, unit: trend.unit) }
    }
}
