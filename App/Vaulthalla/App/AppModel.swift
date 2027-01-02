import Foundation
import LocalAuthentication
import OSLog
import Observation
import SwiftUI
import VHAppLock
import VHCloud
import VHCore
import VHFinder
import VHIdentity
import VHNodes
import VHTransport
import VHVault
import VHVaultAccess

/// App-wide state for the shell: the node registry, what's selected, and each node's connection status.
@Observable
final class AppModel {
    enum Sheet: Identifiable, Hashable {
        case addNode
        /// Add Node prefilled from a `vaulthalla://pair` link.
        case addNodeFromLink(PairLink)
        case pairing(NodeID)

        var id: Self { self }
    }

    private(set) var nodes: [Node] = []
    /// Set when `nodes.json` can't be read. Edits are refused until it's fixed, so the file is never clobbered.
    private(set) var registryProblem: String?

    /// Which server is current, which page of it shows, and whose pages are only being looked at (``ServerNavigation``).
    @ObservationIgnored let navigation = ServerNavigation()
    /// The list the switcher opens (``ServerSwitcher``).
    var isSwitcherOpen = false {
        didSet { if oldValue, !isSwitcherOpen { switcherClosedAt = .now } }
    }
    @ObservationIgnored private var switcherClosedAt = Date.distantPast
    @ObservationIgnored private let defaults: UserDefaults
    /// The page this run opened on, and the one last remembered (``keepPage()``).
    @ObservationIgnored private var openedOn: RestorableSelection?
    @ObservationIgnored private var keptPage: RestorableSelection?
    /// No server's page shows: ``allNodesPage`` does.
    var showsAllNodes: Bool { navigation.isAway }
    /// What shows while no node's page does: Home (the opening page), the All Nodes overview, Recovery Keys across every
    /// node, a Vaulthalla Cloud pane, or This Mac's vaults.
    var allNodesPage: AllNodesPage = .home
    /// The Vaulthalla Cloud pane shown while `allNodesPage` is `.cloud`.
    var cloudSection: CloudSection = .account
    /// Vaulthalla Cloud (optional, hidden until it opens): nil in previews and while neither `cloud.enabled` is set nor
    /// this Mac is linked.
    @ObservationIgnored private(set) var cloud: CloudModel?
    /// This Mac's own vaults (the local space, design/lite-node.md): the app owns them, whatever Vaulthalla Cloud shows,
    /// so the This Mac section shows whenever ``DesktopVaultsFeature`` is on (off by default: nil). Their backing and
    /// recovery custody are composed in from Vaulthalla Cloud (managed storage, the account recovery key).
    @ObservationIgnored private(set) var thisMacVaults: DesktopVaultsModel?
    /// What AI apps may do in those vaults (design/lite-node.md, "Access: one owner"): their grants, in the app-only
    /// keychain group. With ``thisMacVaults`` only, behind the same switch.
    @ObservationIgnored private(set) var thisMacAIApps: AIAppsAccessModel?
    /// AI apps' tools on this Mac's vaults (the socket the bridge reaches them by), behind the same switch.
    @ObservationIgnored private(set) var thisMacAIService: AIAppsService?
    /// This Mac's approval keys on every node (``ApprovalKeys``): one for the account, whether or not Vaulthalla Cloud
    /// shows. Present whenever the app has keys (as sessions are); nil only in previews.
    @ObservationIgnored private(set) var approvals: ApprovalKeys?
    /// AI apps' own pairings and switches (Settings → Agents, a node's Devices page).
    let agents = AgentPairingCoordinator()
    /// Linked servers across the paired nodes (All Nodes, and its Link Servers sheet).
    let linkedServers = LinkedServersModel()
    /// Shared by Settings and the vault and file browsers so one selection registers one domain.
    let finderVaults: FinderVaults
    /// Favourites and muted notifications, by node (design/mac-experience.md §5).
    let preferences: NodePreferences
    /// Watches every node with or without a window: the menu bar item's state and what gets notified.
    let fleet: FleetMonitor
    /// "Open at login", as macOS reports it.
    let loginItem: LoginItemController
    /// The current server, also while ``showsAllNodes``: what the Node menu, reports and the pages mean. Somebody looking through
    /// another server's pages in the sidebar or the switcher doesn't change it.
    var selectedNodeID: NodeID? { navigation.current }
    var selectedSection: NodeSection { navigation.section }
    /// Which page of the Overview shows, and the panel and metric a followed warning points at.
    var healthPage: HealthPage = .summary
    var healthTarget: HealthFocus?
    /// The health card a drill-down should bring forward (a dashboard card id such as "system.fuse"), set when an
    /// All Nodes alert opens a node's Overview. The Overview reads it and sets it back to nil.
    var healthFocus: String?
    /// The finding shown beside the Overview (``inspect(_:on:from:)``).
    var inspectedFinding: InspectedFinding?
    /// The vault the list of vaults should select (``closeVaultPage()``); the list reads it and sets it back to nil.
    var vaultToShow: Int64?
    /// The account the list of users should select (``openPerson(_:on:)``); the list reads it and sets it back to nil.
    var personToShow: Int64?
    /// The vault whose page the Vaults section shows (``openVaultPage(_:on:)``); nil shows the list.
    var vaultPage: VaultPageFocus?
    /// The mirrored vault whose detail the Mirrored Vaults page shows (``openMirror(_:on:)``); nil shows the list.
    var mirrorFocus: MirrorFocus?

    var sheet: Sheet?
    /// The server whose setup guide is open (``SetupGuideSheet``).
    var setupGuideNode: NodeID?
    /// The Pair Another Device sheets open on this Mac, by node: while one's window is open, its pending requests are
    /// listed in the menu bar panel too (issue #96). Registered by the sheet, removed when it closes.
    private(set) var openPairings: [NodeID: PairAnotherDevice] = [:]
    /// The report being filed (the Report a Problem sheet), from a finding, a node or the Help menu.
    var reportRequest: ReportRequest?
    /// Acknowledge, silence or turn back on, per finding while it runs or after it was refused (`FindingActions`).
    var findingActivity: [String: FindingActivity] = [:]
    var columnVisibility: NavigationSplitViewVisibility = .all
    private(set) var navigationGeneration = 0
    var nodePendingRename: Node?
    var nodePendingRemoval: Node?
    /// A failed edit, shown as an alert.
    var errorMessage: String?
    /// While this Mac's own Vaulthalla server is being set up without a code (``LocalNodeSetup``).
    var settingUpLocalNode = false
    @ObservationIgnored private var localNodeSetup: LocalNodeSetup?
    /// Why a `vaulthalla://pair` link couldn't be used, shown as an alert.
    var pairLinkProblem: String?
    /// Why a `vaulthalla://files` link (Finder's Open in Vaulthalla) couldn't be followed at all, shown as one alert.
    /// When it could be followed part of the way, Files says so in place instead (``FilesWorkspace/linkNotice``).
    var filesLinkProblem: String?
    /// What a pairing link said about a node added from it: the server key to insist on while pairing (the code
    /// still decides) and the server id it named. Kept in memory only, until that node pairs or is removed.
    @ObservationIgnored private var pairingHints: [NodeID: PairingHint] = [:]

    struct PairingHint: Hashable {
        var serverSPKISHA256: Data?
        var serverNodeID: String?
    }

    /// Statuses reported by live connections. Absent means nothing is connected (see `status(for:)`).
    private var liveStatus: [NodeID: NodeConnectionStatus] = [:]
    /// Why a node with a session is offline, in the session's words.
    private var offlineReasons: [NodeID: String] = [:]
    /// Where each node's device key lives, as its session (or pairing) reported it.
    private(set) var keyBackends: [NodeID: KeyBackend] = [:]
    /// Paired nodes whose session gave up for good (key missing, unannounced server key): only pairing again helps.
    private(set) var nodesNeedingPairing: Set<NodeID> = []
    /// What each node's session negotiated with `meta.hello` (design/architecture.md §3, "Protocol negotiation").
    /// Absent: not settled yet, support unknown.
    private(set) var nodeProtocols: [NodeID: NodeProtocol] = [:]
    /// The route each node's session takes (endpoint, class, RTT, the selection behind it), as it last reported.
    private(set) var routes: [NodeID: NodeRoute] = [:]
    /// What each node's transfers report (throughput, part size and concurrency, tuning); absent: nothing reported.
    private(set) var transferStats: [NodeID: TransferStats] = [:]
    /// "Test connection" per node: running, or what it found last.
    private(set) var connectionTests: [NodeID: ConnectionTestState] = [:]

    enum ConnectionTestState: Hashable {
        case running
        case finished(ConnectionTestResult)
    }

    /// What "Test connection" runs: the endpoint selection again (previews), and with live sessions also a calibration
    /// over the node's `/transfer/*` lanes where it announces `device.lanes.transfer` (`ConnectionTests.calibrating`).
    @ObservationIgnored var connectionTest: ConnectionTest = ConnectionTests.route
    /// Where transfer code reports `TransferStats`.
    @ObservationIgnored let transferStatsBoard: TransferStatsBoard
    @ObservationIgnored private var statsWatch: Task<Void, Never>?
    /// Each node's HTTP lanes (the Files section, Test Connection), made on first use and kept while the node is
    /// listed, with the feed that reports their transfer monitor to `transferStatsBoard`.
    @ObservationIgnored private var laneServices: [NodeID: NodeFileLanes] = [:]
    @ObservationIgnored private var statsFeeds: [NodeID: TransferStatsFeed] = [:]
    /// Nodes whose transfers run with automatic tuning off (the Connection panel's switch): fixed part size and
    /// concurrency. Saved in UserDefaults under `transferTuningKey` (node ids only, nothing secret).
    private(set) var tuningDisabled: Set<NodeID> = AppModel.savedTuningDisabled()
    static let transferTuningKey = "transfers.automaticTuningOff"
    /// Whether this app manages the device keys and the node list (it holds the credential lease) or only reads
    /// what another process manages (design/architecture.md §3, "Credential ownership").
    private(set) var credentialRole: CredentialRole
    /// The process managing them while this app is a consumer, as it recorded itself.
    private(set) var credentialOwner: CredentialLease.Holder?

    @ObservationIgnored let store: NodeStore
    /// Where the registry lives and what launch did to it (the App Group migration). It also keeps the leases
    /// alive: the registry's, and after a migration the old location's. nil when run against a given store.
    @ObservationIgnored let registry: RegistryOwnership?
    /// One live session per paired node. nil in previews, which never connect.
    @ObservationIgnored private(set) var sessions: NodeSessions?
    /// Each connected node's server data (`queries(for:)`), kept while its session lives.
    @ObservationIgnored private var queryStores: [NodeID: NodeQueries] = [:]
    /// Each node's lockbox flows (`lockboxCoordinator(for:)`), made on first use.
    @ObservationIgnored var lockboxCoordinators: [NodeID: LockboxCoordinator] = [:]
    /// Each node's All Nodes figures (`pulse(for:)`), on the node's current query store.
    @ObservationIgnored private var pulses: [NodeID: NodePulse] = [:]
    /// What each node's sync is doing, live (`syncFeed(for:)`), on the node's current query store.
    @ObservationIgnored private var syncFeeds: [NodeID: SyncFeed] = [:]
    /// Whether the app is active with a visible window: polling runs only then (`AppActivity`).
    @ObservationIgnored private var isAppActive = true
    /// Logs a main thread that stops answering while the app is in front (issue #156). Runs only with live sessions.
    @ObservationIgnored private let mainThreadWatchdog = MainThreadWatchdog()
    /// Vault key backups to 1Password across every node (Recovery Keys).
    @ObservationIgnored let recoveryKeys: RecoveryKeysModel
    /// The identity gates on this Mac (Settings ▸ Security): the optional app lock, the sensitive views (desktop#7)
    /// and pausing AI apps while locked. ``lock`` is observable itself.
    @ObservationIgnored let gates: IdentityGates
    var lock: IdentityLock { gates.lock }
    /// ⌘K (``PaletteController``).
    @ObservationIgnored let palette: PaletteController
    /// The nodes' identity checks (protected vaults, node-wide gates): answered on demand, at unlock and ended at lock.
    let identityChecks = NodeIdentityChecks()
    /// While a consumer: follows the owner's changes to the registry and takes the lease over once the owner exits.
    @ObservationIgnored private var ownerWatch: Task<Void, Never>?
    #if DEBUG
    @ObservationIgnored private var previewTransports: [NodeID: any NodeTransport] = [:]
    #endif

    /// `store` and `keys` carry the credential lease when this app owns the credentials; without it (or while
    /// another process holds it) the model is a consumer: it shows the registry read-only and edits are refused.
    init(store: NodeStore, keys: DeviceKeys? = nil, recoveryKeys: RecoveryKeysModel = RecoveryKeysModel(),
         registry: RegistryOwnership? = nil, transferStats: TransferStatsBoard = .shared,
         defaults: UserDefaults = .standard) {
        self.store = store
        self.registry = registry
        self.recoveryKeys = recoveryKeys
        self.transferStatsBoard = transferStats
        finderVaults = FinderVaults(defaults: defaults)
        palette = PaletteController(defaults: defaults)
        // Favourites, mutes and the notification switches are this Mac's preferences (`defaults`: previews pass a
        // throwaway suite). What was already notified is kept next to the node list; previews (no keys) keep nothing.
        let preferences = NodePreferences(defaults: defaults)
        self.preferences = preferences
        fleet = FleetMonitor(preferences: preferences,
                             memoryURL: keys == nil ? nil
                                 : store.fileURL.deletingLastPathComponent().appending(path: "notified.json"),
                             defaults: defaults)
        loginItem = LoginItemController(service: MainAppLoginItem(), appliesDefault: MainAppLoginItem.appliesDefault)
        // Only a model with keys tells the MCP bridge about the lock (beside the registry it reads): previews write
        // nothing.
        gates = Self.makeGates(defaults: defaults,
                               shareURL: keys == nil ? nil : AppLockShare.fileURL(besideRegistry: store.fileURL))
        self.defaults = defaults
        credentialRole = store.role
        loadNodes()
        recoveryKeys.app = self
        agents.app = self
        linkedServers.app = self
        fleet.app = self
        palette.app = self
        identityChecks.app = self
        gates.lock.onUnlock = { [weak self] context in await self?.identityChecks.unlocked(with: context) }
        gates.lock.onLock = { [weak self] _ in self?.identityChecks.locked() }
        if let keys {
            let approvals = ApprovalKeys(items: LeasedAccountItems(items: KeychainAccountItemStore.standard(),
                                                                   lease: store.lease))
            self.approvals = approvals
            let cloud = CloudModel(lease: store.lease, approvals: approvals)
            if DesktopVaultsFeature.isEnabled() {
                // This Mac keeps vaults in the person's own bucket with no cloud account; Vaulthalla Cloud's managed
                // storage is one more choice when this build has a cloud client.
                let services = cloud.vaultServices(vaultItems: .app(lease: store.lease))
                let vaults = DesktopVaultsModel(managed: services.map { ($0.backing, $0.custody) },
                                                vaultItems: .app(lease: store.lease))
                vaults.kitKeeper = recoveryKeys.kitKeeper
                let aiApps = AIAppsAccessModel(grants: AIAppGrants(store: .standard()))
                aiApps.checkBridges = { await AgentAppsModel.bridgeStates() }
                vaults.aiApps = aiApps
                thisMacAIApps = aiApps
                thisMacVaults = vaults
                // This Mac as a node to AI apps: the app decides and acts, the bridge only carries.
                let service = AIAppsService(grants: aiApps.grants, vaults: vaults, paused: gates.agentPause)
                aiApps.onChange = { [weak service] in service?.changed() }
                vaults.onVaultsChange = { [weak service] in service?.changed() }
                gates.agentPause.onChange { [weak service] in Task { @MainActor in service?.changed() } }
                thisMacAIService = service
                service.start()
                Task { await vaults.start() }
            }
            if cloud.isVisible {
                cloud.app = self
                self.cloud = cloud
            }
            sessions = NodeSessions(keys: keys, registry: store) { [weak self] id, event in self?.handle(event, from: id) }
            sessions?.identityResponder = { [weak self] id in self?.identityChecks.gate(for: id) }
            syncSessions()
            recoveryKeys.start()
            if credentialRole == .consumer { watchOwner() }
            watchTransferStats()
            startWatchingFleet()
            connectionTest = ConnectionTests.calibrating { [weak self] session throws(TransferError) in
                guard let lanes = await self?.fileLanes(for: session.nodeID) else { throw .cancelled }
                return try await lanes.testConnection()
            }
        }
        openLastPage()
    }

    private static func makeGates(defaults: UserDefaults, shareURL: URL?) -> IdentityGates {
        #if DEBUG
        // `-VHDebugLockScreen YES|failed` and `-VHDebugSettings security` (DebugSnapshot): throwaway preferences and a
        // check that never really runs, so a snapshot never prompts or changes this Mac's settings.
        let debug = UserDefaults.standard
        if let mode = debug.string(forKey: "VHDebugLockScreen") ?? debug.string(forKey: "VHDebugSettings").map({ _ in "" }) {
            let suite = "sh.vaulthalla.app.debug-gates"
            let throwaway = UserDefaults(suiteName: suite) ?? .standard
            throwaway.removePersistentDomain(forName: suite)
            throwaway.set(!mode.isEmpty, forKey: AppLockPreferences.enabledKey)
            let outcome: AppLockAuthOutcome<LAContext> = mode == "failed"
                ? .failed("Touch ID is locked out. Use your Mac's password.") : .cancelled
            return IdentityGates(defaults: throwaway, shareURL: nil) { _ in outcome }
        }
        #endif
        return IdentityGates(defaults: defaults, shareURL: shareURL)
    }

    /// Follows what transfer code reports, for the status view.
    private func watchTransferStats() {
        guard statsWatch == nil else { return }
        let updates = transferStatsBoard.updates()
        statsWatch = Task { [weak self] in
            for await (id, stats) in updates {
                guard let self else { return }
                self.transferStats[id] = stats
            }
        }
    }

    /// Runs "Test connection" on the node's session (no-op without one).
    func testConnection(for id: NodeID) {
        guard connectionTests[id] != .running, let session = sessions?.session(for: id) else { return }
        connectionTests[id] = .running
        let test = connectionTest
        Task { [weak self] in
            let result = await test(session)
            self?.connectionTests[id] = .finished(result)
        }
    }

    // MARK: - Transfers

    /// The node's HTTP lanes, made on first use: its transfer monitor starts with the node's tuning switch and its
    /// route's class, and reports to `transferStatsBoard` from then on.
    func fileLanes(for id: NodeID) -> NodeFileLanes {
        if let existing = laneServices[id] { return existing }
        let made = NodeFileLanes(nodeID: id) { [weak self] in self?.sessions?.session(for: id) }
        laneServices[id] = made
        if let monitor = made.transferMonitor {
            monitor.setTuningEnabled(!tuningDisabled.contains(id))
            if let route = routes[id] { monitor.setEndpointClass(TransferEndpointClass(route.transportClass)) }
            statsFeeds[id] = TransferStatsFeed(monitor: monitor, node: id, board: transferStatsBoard)
        }
        return made
    }

    private func dropFileLanes(for id: NodeID) {
        statsFeeds.removeValue(forKey: id)?.stop()
        laneServices[id] = nil
    }

    /// Whether the node's transfers adapt part size and concurrency to the measured link.
    func automaticTuning(for id: NodeID) -> Bool {
        !tuningDisabled.contains(id)
    }

    /// The Connection panel's switch: applies to the node's transfers now (parts already sent are unaffected) and
    /// is remembered for the next launch.
    func setAutomaticTuning(_ enabled: Bool, for id: NodeID) {
        guard enabled != automaticTuning(for: id) else { return }
        if enabled { tuningDisabled.remove(id) } else { tuningDisabled.insert(id) }
        saveTuningDisabled()
        laneServices[id]?.transferMonitor?.setTuningEnabled(enabled)
    }

    private static func savedTuningDisabled() -> Set<NodeID> {
        let saved = UserDefaults.standard.stringArray(forKey: transferTuningKey) ?? []
        return Set(saved.map { NodeID(rawValue: $0) })
    }

    private func saveTuningDisabled() {
        let ids = tuningDisabled.map(\.rawValue).sorted()
        if ids.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.transferTuningKey)
        } else {
            UserDefaults.standard.set(ids, forKey: Self.transferTuningKey)
        }
    }

    /// Whether the node has a session "Test connection" can run on.
    func canTestConnection(for id: NodeID) -> Bool {
        sessions?.session(for: id) != nil && connectionTests[id] != .running
    }

    var isCredentialOwner: Bool { credentialRole == .owner }

    /// The device keys pairing creates and sessions present.
    var deviceKeys: DeviceKeys? { sessions?.keys }

    var registryURL: URL { store.fileURL }

    var selectedNode: Node? {
        selectedNodeID.flatMap(node(withID:))
    }

    func node(withID id: NodeID) -> Node? {
        nodes.first { $0.id == id }
    }

    /// The record as the registry holds it now, for an edit: AI apps' own pairings are written beside the app's
    /// edits (``AgentPairings``), and an edit made from a stale copy would drop them.
    private func record(_ id: NodeID) -> Node? {
        (try? store.reload())?.first { $0.id == id } ?? node(withID: id)
    }

    // MARK: - Registry

    func loadNodes() {
        do {
            nodes = try store.reload()
            registryProblem = nil
        } catch {
            nodes = []
            registryProblem = Self.message(for: error)
        }
        let wasEntered = navigation.entered != nil
        if navigation.keep(only: nodes.map(\.id)) {
            Self.navigationLog.notice("Selected window node disappeared from the registry")
            if wasEntered { showHome() }
        }
        syncSessions()
    }

    /// Saves a new, unpaired node and selects it. `namedByUser`: the operator typed the name, so pairing keeps it
    /// instead of taking the server's.
    @discardableResult
    func addNode(displayName: String, endpoint: NodeEndpoint, namedByUser: Bool = false,
                 endpoints: [AdvertisedEndpoint] = [], hint: PairingHint? = nil) -> Node? {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let node = Node(id: .local(), displayName: name.isEmpty ? endpoint.host : name, endpoint: endpoint,
                        isNamedByUser: namedByUser && !name.isEmpty, endpoints: endpoints)
        guard edit({ try store.add(node) }) else { return nil }
        pairingHints[node.id] = hint
        selectNode(node.id, section: .overview)
        return node
    }

    /// The saved node that already is this server, if any; used to stop the same server being added twice. It matches
    /// the address (the configured one, or one the node advertised other than loopback, which every node has) or,
    /// where both are known, the server's install id (`serverNodeID`, from Bonjour's TXT `node_id` or a pairing link).
    func existingNode(at endpoint: NodeEndpoint?, serverNodeID: String? = nil) -> Node? {
        if let serverNodeID, let match = nodes.first(where: { $0.serverNodeID == serverNodeID }) { return match }
        guard let endpoint else { return nil }
        func same(_ other: NodeEndpoint) -> Bool {
            other.host.caseInsensitiveCompare(endpoint.host) == .orderedSame && other.port == endpoint.port
        }
        if let match = nodes.first(where: { same($0.endpoint) }) { return match }
        return nodes.first { node in
            node.endpoints.contains { $0.kind != .loopback && !TransportSecurity.isLoopback($0.host) && same($0.endpoint) }
        }
    }

    func rename(_ id: NodeID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var node = record(id), node.displayName != trimmed else { return }
        node.displayName = trimmed
        node.isNamedByUser = true
        edit { try store.update(node) }
    }

    func remove(_ id: NodeID) {
        let removed = record(id)
        // AI apps' own devices on the node go with it: revoked (this Mac's session while it lasts, else each app's
        // own), their keys deleted; any the node couldn't be told about are named for the person.
        if let removed, !removed.agentIdentities.isEmpty || !removed.pendingAgentRevocations.isEmpty,
           isCredentialOwner {
            let session = sessions?.session(for: id)
            Task { await agents.nodeRemoved(removed, macSession: session) }
        }
        guard edit({ try store.remove(id) }) else { return }
        preferences.forget(id)
        finderVaults.forgetSelections(for: id)
        // Removing this Mac's own server is a choice: it isn't added back on its own.
        if let removed { LocalNodeSetup.recordRemoval(of: removed) }
        liveStatus[id] = nil
        queryStores[id] = nil
        pulses[id] = nil
        syncFeeds[id] = nil
        keyBackends[id] = nil
        nodeProtocols[id] = nil
        routes[id] = nil
        pairingHints[id] = nil
        connectionTests[id] = nil
        transferStats[id] = nil
        dropFileLanes(for: id)
        if tuningDisabled.remove(id) != nil { saveTuningDisabled() }
        nodesNeedingPairing.remove(id)
        // The key was filed under this node's local id; nothing else can use it.
        if let keys = deviceKeys, isCredentialOwner {
            Task { try? await keys.deleteIdentity(for: id.rawValue) }
        }
        // No other server takes its place: the next one is chosen.
        let wasEntered = navigation.entered == id
        if navigation.keep(only: nodes.map(\.id)), wasEntered { showHome() }
    }

    /// Starts setting up this Mac's own Vaulthalla server when it has one (``LocalNodeSetup``): now, and while running.
    func setUpLocalNode() {
        guard localNodeSetup == nil, deviceKeys != nil else { return }
        let setup = LocalNodeSetup()
        localNodeSetup = setup
        setup.start(model: self)
    }

    /// Sidebar drag-to-reorder. Offsets outside the node list (a drop SwiftUI reports against some other row) are
    /// ignored rather than applied as a wrong move.
    func moveNodes(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty, source.allSatisfy(nodes.indices.contains), (0...nodes.count).contains(destination)
        else { return }
        var reordered = nodes
        reordered.move(fromOffsets: source, toOffset: destination)
        edit { try store.reorder(reordered.map(\.id)) }
    }

    /// Records a pairing outcome. The pairing client (VHIdentity/VHTransport) calls this; the shell never invents one.
    func updatePairing(_ pairing: PairingState, for id: NodeID) {
        guard var node = record(id) else { return }
        node.pairing = pairing
        edit { try store.update(node) }
    }

    /// Before a pairing attempt: the node's session (if any) stops, so the old key isn't in use while it's replaced.
    func prepareForPairing(_ id: NodeID) {
        sessions?.stop(id)
        liveStatus[id] = nil
        offlineReasons[id] = nil
        queryStores[id] = nil
        nodeProtocols[id] = nil
        routes[id] = nil
        nodesNeedingPairing.remove(id)
    }

    /// Whether the node is paired on paper but needs pairing again to connect.
    func needsPairingAgain(_ id: NodeID) -> Bool {
        nodesNeedingPairing.contains(id)
    }

    /// The owner approved this Mac: pin the server's key, take the server's name unless the operator chose one, and
    /// connect as a Device session. `serverNodeID` nil (an interrupted pairing finished later, when the node didn't
    /// say) keeps what the record has; `select`: false when it finishes without the person looking (at launch).
    func pairingApproved(_ id: NodeID, serverNodeID: String?, serverName: String, deviceID: String, serverSPKI: Data,
                         backend: KeyBackend, select: Bool = true) {
        guard var node = record(id) else { return }
        node.pairing = .paired(serverSPKISHA256: serverSPKI, deviceID: deviceID, since: .now)
        if let serverNodeID { node.serverNodeID = serverNodeID }
        node.nextServerSPKISHA256 = nil
        node.pairingAttempt = nil
        pairingHints[id] = nil
        let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !node.isNamedByUser, !name.isEmpty { node.displayName = name }
        keyBackends[id] = backend
        guard edit({ try store.update(node) }) else { return }
        if select { selectNode(id, section: .overview) }
    }

    /// The code is on screen: the attempt is recorded, so an approval this app doesn't live to hear can still be
    /// finished (``PairingRecovery``). Denied or expired, it is dropped.
    func pairingAttemptChanged(_ id: NodeID, to attempt: PairingAttempt?) {
        guard var node = record(id), !node.pairing.isPaired, node.pairingAttempt != attempt else { return }
        node.pairingAttempt = attempt
        edit { try store.update(node) }
    }

    /// At launch: a node whose pairing was interrupted with the code on screen (the app crashed or quit) and that the
    /// owner approved meanwhile is finished now, pinned to the server key that code was computed with. Anything else
    /// waits for the person to pair, where ``PairingRecovery`` runs in full.
    func resumeInterruptedPairings() {
        guard isCredentialOwner, let keys = deviceKeys else { return }
        for node in nodes where !node.pairing.isPaired {
            guard let attempt = node.pairingAttempt else { continue }
            Task {
                guard let identity = try? await keys.identity(for: node.id.rawValue),
                      case .probe = PairingRecovery.first(attempt: attempt, deviceID: identity.deviceID) else { return }
                let standing = await NodeKeyProbe().standing(of: identity, at: node.endpoint,
                                                             pinnedTo: attempt.serverSPKISHA256)
                guard case .finish(_, let serverNodeID) = PairingRecovery.after(standing, attempt: attempt,
                                                                                 refusedAsKnown: false),
                      self.node(withID: node.id)?.pairing.isPaired == false else { return }
                Logger(subsystem: "sh.vaulthalla.app", category: "pairing").notice("finished an interrupted pairing")
                pairingApproved(node.id, serverNodeID: serverNodeID, serverName: "", deviceID: identity.deviceID,
                                serverSPKI: attempt.serverSPKISHA256, backend: identity.backend, select: false)
            }
        }
    }

    @discardableResult
    private func edit(_ change: () throws -> [Node]) -> Bool {
        do {
            nodes = try change()
            syncSessions()
            return true
        } catch {
            errorMessage = Self.message(for: error)
            return false
        }
    }

    // MARK: - Credential ownership

    /// A consumer re-reads the registry the owner writes, and takes the lease as soon as the owner lets go of it
    /// (quits or crashes). The sessions then restart as owners (`NodeSessions.sync`).
    private func watchOwner() {
        guard ownerWatch == nil, let lease = store.lease else { return }
        credentialOwner = lease.currentHolder()
        ownerWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                if (try? lease.acquire()) != nil {
                    self.credentialRole = self.store.role
                    self.credentialOwner = nil
                    self.ownerWatch = nil
                    self.loadNodes()
                    return
                }
                self.followOwner(holder: lease.currentHolder())
            }
        }
    }

    /// Picks up what the owner saved since the last look.
    private func followOwner(holder: CredentialLease.Holder?) {
        if holder != credentialOwner { credentialOwner = holder }
        guard let saved = try? store.reload() else { return }
        if saved != nodes || registryProblem != nil { loadNodes() }
    }

    // MARK: - Sessions

    private func syncSessions() {
        guard let sessions else { return }
        sessions.sync(nodes)
        let live = sessions.nodeIDs
        for id in liveStatus.keys where !live.contains(id) {
            liveStatus[id] = nil
            offlineReasons[id] = nil
        }
        for id in queryStores.keys where !live.contains(id) {
            queryStores[id] = nil
        }
        for id in pulses.keys where !live.contains(id) {
            pulses[id] = nil
        }
        for id in syncFeeds.keys where !live.contains(id) {
            syncFeeds[id] = nil
        }
        for id in nodeProtocols.keys where !live.contains(id) {
            nodeProtocols[id] = nil
        }
        for id in routes.keys where !live.contains(id) {
            routes[id] = nil
        }
    }

    private func handle(_ event: NodeSession.Event, from id: NodeID) {
        switch event {
        case .status(let status):
            switch status {
            case .connecting: setConnectionStatus(.connecting, for: id)
            case .online:
                let cameOnline = liveStatus[id] != .online
                setConnectionStatus(.online, for: id)
                if cameOnline {
                    Task { await recoveryKeys.pollNodes() }
                    Task { await catchUpOnDownloads(of: id) }
                }
            case .offline(let reason):
                offlineReasons[id] = reason
                setConnectionStatus(.offline, for: id)
            case .revoked: setConnectionStatus(.revoked, for: id)
            }
            if case .offline = status {} else {
                offlineReasons[id] = nil
                nodesNeedingPairing.remove(id)
            }
            queryStores[id]?.connectionChanged(online: status == .online, connecting: status == .connecting)
            // Each connection subscribes to health.changed anew (where the node has it); a drop falls back to polling.
            pulses[id]?.connectionChanged(online: status == .online)
            // The sync feed follows without a window too: the menu bar panel shows running uploads.
            let known = syncFeeds[id]
            let feed = status == .online ? syncFeed(for: id) : known   // a new one connects by itself
            if let feed, feed === known { feed.connectionChanged(online: status == .online) }
            fleet.connectionChanged(id, online: status == .online)
            // Revocations of AI apps' devices this node still owes go out once it is back.
            if status == .online, isCredentialOwner, let keys = deviceKeys,
               record(id)?.pendingAgentRevocations.isEmpty == false {
                let pairings = AgentPairings(store: store, keys: keys)
                let transport = cloudTransport(for: id)
                Task { [weak self] in
                    await pairings.retryPending(on: id, macSession: transport)
                    self?.loadNodes()
                }
            }
        case .recordChanged(let pairing, let next):
            guard var node = record(id) else { return }
            node.pairing = pairing
            node.nextServerSPKISHA256 = next
            edit { try store.update(node) }
        case .identity(_, let backend):
            keyBackends[id] = backend
        case .pairingRequired:
            nodesNeedingPairing.insert(id)
        case .protocolNegotiated(let settled):
            nodeProtocols[id] = settled
            queryStores[id]?.protocolChanged(settled)
            leaveMissingPage(on: id)
        case .route(let route):
            routes[id] = route
            // Learning starts over when the class of route changes (a LAN estimate says nothing about a WAN route).
            laneServices[id]?.transferMonitor?.setEndpointClass(TransferEndpointClass(route.transportClass))
        case .endpointsChanged(let endpoints, let advertisedAt, let lastGood):
            // Routing hints from an owner session: saving them doesn't restart it (they aren't part of its basis).
            guard var node = record(id),
                  node.endpoints != endpoints || node.lastAdvertisedAt != advertisedAt || node.lastGood != lastGood
            else { return }
            node.endpoints = endpoints
            node.lastAdvertisedAt = advertisedAt
            node.lastGood = lastGood
            edit { try store.update(node) }
        case .healthChanged(let change):
            pulses[id]?.healthChanged(change)
        case .syncProgress(let change):
            syncFeeds[id]?.changed(change)
        case .lockboxChanged(let change):
            // The Lockboxes table refetches if it's on screen; the notification decides on its own (LockboxParts).
            queryStores[id]?.invalidate(prefix: "lockbox")
            lockboxChanged(change, on: id)
        case .shareTransferNoticed(let noticed):
            queryStores[id]?.invalidate(prefix: "share")
            shareTransferNoticed(noticed.notice, on: id)
        case .shareDownloadRefused(let event):
            queryStores[id]?.invalidate(prefix: "share")
            shareDownloadRefused(event, on: id)
        case .proxyMirrorAsked(let asked):
            queryStores[id]?.invalidate(prefix: "share.through")
            proxyMirrorAsked(asked, on: id)
        }
    }

    /// The route the node's session takes, as it last reported; nil before its first selection.
    func route(for id: NodeID) -> NodeRoute? {
        routes[id]
    }

    // MARK: - Protocol

    /// What the node's session negotiated; nil while unknown (not connected yet, or no answer).
    func nodeProtocol(for id: NodeID) -> NodeProtocol? {
        nodeProtocols[id]
    }

    /// Why this build can't work with the node, when its protocol range doesn't overlap: the node stays listed and
    /// connected, its sections say what to update, and feature calls are refused unsent.
    func incompatibility(for node: Node) -> ProtocolMismatch? {
        nodeProtocols[node.id]?.mismatch
    }

    /// Why a node's session is offline, when it said.
    func offlineReason(for id: NodeID) -> String? {
        if isSilent(id) { return "The server doesn't answer." }
        return liveStatus[id] == .offline ? offlineReasons[id] : nil
    }

    private static func message(for error: any Error) -> String {
        (error as? NodeStore.Failure)?.description ?? error.localizedDescription
    }

    // MARK: - Pairing windows opened here

    func pairingOpened(_ pairing: PairAnotherDevice, on id: NodeID) { openPairings[id] = pairing }

    func pairingClosed(_ pairing: PairAnotherDevice, on id: NodeID) {
        if openPairings[id] === pairing { openPairings[id] = nil }
    }

    // MARK: - Server data

    /// The node's query store, made on first use while it has a session. Views get it through `liveQueries(for:)`.
    func queries(for id: NodeID) -> NodeQueries? {
        if let existing = queryStores[id] { return existing }
        guard let sessions, sessions.session(for: id) != nil else { return nil }
        let made = NodeQueries(transport: SessionTransport { [weak sessions] in sessions?.session(for: id) })
        made.isActive = isAppActive
        made.connectionChanged(online: liveStatus[id] == .online, connecting: liveStatus[id] == .connecting)
        made.protocolChanged(nodeProtocols[id])
        queryStores[id] = made
        return made
    }

    /// The store a section shows server data from: while the node is online, and through a reconnect once it has
    /// answered (the views keep the last data with a "reconnecting" banner). nil means the section shows why the
    /// node isn't available instead, also for a node whose protocol this build doesn't speak.
    func liveQueries(for node: Node) -> NodeQueries? {
        if incompatibility(for: node) != nil { return nil }
        switch connection(of: node) {
        case .online:
            return queries(for: node.id)
        case .connecting, .offline:
            guard let existing = queryStores[node.id], existing.hasAnswered else { return nil }
            return existing
        case .notPaired, .revoked:
            return nil
        }
    }

    /// The node's All Nodes figures while it has server data to show (`liveQueries(for:)`), made on first use and
    /// remade when the node's query store is (a new session).
    func pulse(for node: Node) -> NodePulse? {
        guard let queries = liveQueries(for: node) else { return nil }
        if let existing = pulses[node.id], existing.queries === queries { return existing }
        let made = NodePulse(queries: queries)
        pulses[node.id] = made
        if liveStatus[node.id] == .online { made.connectionChanged(online: true) }
        return made
    }

    /// What the node's sync is doing, live; made on first use and remade when the node's query store is. Nil without a
    /// session.
    func syncFeed(for id: NodeID) -> SyncFeed? {
        guard let queries = queries(for: id) else { return nil }
        if let existing = syncFeeds[id], existing.queries === queries { return existing }
        let made = SyncFeed(queries: queries)
        syncFeeds[id] = made
        if liveStatus[id] == .online { made.connectionChanged(online: true) }
        return made
    }

    /// The menu bar icon's sync sign, over every node that isn't muted (as the rest of the icon). Reading the node's
    /// connection first also has the icon look again when one comes online: `syncFeed(for:)` alone is not observed.
    var syncSign: SyncSign? {
        SyncSign.of(nodes.filter { status(for: $0) == .online && !preferences.isMuted($0.id) }
            .compactMap { syncFeed(for: $0.id)?.sign })
    }

    /// The app became active or inactive, or its window was hidden or shown: polling follows.
    func setAppActive(_ active: Bool) {
        if sessions != nil { mainThreadWatchdog.setRunning(active) }
        guard active != isAppActive else { return }
        isAppActive = active
        Self.navigationLog.notice("App active=\(active, privacy: .public)")
        for store in queryStores.values { store.isActive = active }
        recoveryKeys.appActivityChanged(active)
        if active, sessions != nil, finderVaults.loaded {
            Task { await finderVaults.refresh() }
        }
    }

    /// How key backup reaches a node: its live session (or PREVIEW DATA), nil while it has none.
    func keyTransport(for id: NodeID) -> (any NodeTransport)? {
        #if DEBUG
        if let preview = previewTransports[id] { return preview }
        #endif
        guard let sessions, sessions.session(for: id) != nil else { return nil }
        return SessionTransport { [weak sessions] in sessions?.session(for: id) }
    }

    /// The node's lockbox flows (create, open, finish, reconcile) with this Mac as the opener: keys in the account's
    /// keychain items (written only while this app holds the credential lease), through the node's live session (or
    /// PREVIEW DATA, with keys in memory). Made on first use; nil while the node has no session.
    func lockboxCoordinator(for id: NodeID) -> LockboxCoordinator? {
        if let existing = lockboxCoordinators[id] { return existing }
        let made: LockboxCoordinator
        #if DEBUG
        if let preview = previewTransports[id] {
            made = LockboxCoordinator(node: id, transport: preview, store: LockboxesPreviewData.keyStore(for: id),
                                      keys: LockboxKeys(preferEnclave: false))
            lockboxCoordinators[id] = made
            return made
        }
        #endif
        guard let transport = keyTransport(for: id) else { return nil }
        let items = LeasedAccountItems(items: KeychainAccountItemStore.standard(), lease: store.lease)
        made = LockboxCoordinator(node: id, transport: transport, store: LockboxKeyStore(leased: items))
        lockboxCoordinators[id] = made
        return made
    }

    /// A node's live session as a transport (or PREVIEW DATA), nil while it has none: linked servers.
    func transport(for id: NodeID) -> (any NodeTransport)? {
        keyTransport(for: id)
    }

    /// ⌘R: refetch what the selected node's visible section shows.
    func refreshVisible() {
        // Home shows what the fleet monitor keeps: it asks every online node now, figures included.
        if showsAllNodes, allNodesPage == .home {
            Task { await fleet.checkNow(figures: true) }
            return
        }
        if showsAllNodes, allNodesPage == .overview {
            for node in nodes { if let pulse = pulse(for: node) { Task { await pulse.refresh() } } }
            return
        }
        guard !showsAllNodes, let node = selectedNode else { return }
        liveQueries(for: node)?.refreshObserved()
    }

    var canRefreshVisible: Bool {
        if showsAllNodes {
            return [.home, .overview].contains(allNodesPage) && nodes.contains(where: isConnected)
        }
        guard let node = selectedNode else { return false }
        return isConnected(node)
    }

    #if DEBUG
    /// PREVIEW DATA: shows `route` and `stats` for a node without a session.
    func usePreviewRoute(_ route: NodeRoute, stats: TransferStats?, for id: NodeID) {
        routes[id] = route
        transferStats[id] = stats
    }

    /// PREVIEW DATA: serves `node` from canned answers and reports it online, without a session, as running what
    /// `negotiated` says.
    func usePreviewData(for id: NodeID, transport: any NodeTransport, negotiated: NodeProtocol? = nil) {
        let made = NodeQueries(transport: transport)
        made.isActive = isAppActive
        nodeProtocols[id] = negotiated
        made.protocolChanged(negotiated)
        queryStores[id] = made
        liveStatus[id] = .online
        previewTransports[id] = transport
    }

    /// PREVIEW DATA: this Mac's own vaults, made up (`-VHDebugThisMac full|empty|problem`).
    func usePreviewVaults(_ scene: String) {
        (thisMacVaults, thisMacAIApps) = (.preview(scene), .preview())
    }
    #endif

    // MARK: - Connection status

    /// How this Mac stands with the node, for everything that says so. A server that keeps its connection and gives no answer
    /// (``NodeQueries/reach``) is offline to whoever looks at it.
    func status(for node: Node) -> NodeConnectionStatus {
        isSilent(node.id) ? .offline : connection(of: node)
    }

    /// Whether the node can be asked, silent or not: asking is how a silent one is found to be back.
    func isConnected(_ node: Node) -> Bool { connection(of: node) == .online }

    private func isSilent(_ id: NodeID) -> Bool { liveStatus[id] == .online && queries(for: id)?.reach == .away }

    private func connection(of node: Node) -> NodeConnectionStatus {
        liveStatus[node.id] ?? NodeConnectionStatus(resting: node.pairing)
    }

    /// The transport's hook: report what a node's connection is doing, or `nil` once nothing is connected.
    func setConnectionStatus(_ status: NodeConnectionStatus?, for id: NodeID) {
        guard liveStatus[id] != status else { return }
        liveStatus[id] = status
        Self.navigationLog.notice("Node connection node=\(id.rawValue, privacy: .private(mask: .hash)) state=\(status?.label ?? "idle", privacy: .public)")
    }

    // MARK: - Menu bar and notifications

    /// With live sessions: the fleet is watched whether or not a window is open, what it finds is posted as
    /// notifications, and a click on one lands here.
    private func startWatchingFleet() {
        let hub = NotificationHub.shared
        hub.activate()
        hub.onOpen = { [weak self] route in self?.follow(route) }
        hub.onFindingAction = { [weak self] action, id, alert in
            await self?.act(action, on: alert, node: id)?.message
        }
        fleet.post = { hub.post($0) }
        fleet.start()
    }

    /// Once per launch, for the real app only (not previews or scripted runs): open at login is on by default while
    /// the menu bar item is shown, and macOS is asked for notification permission the first time.
    func applyLaunchDefaults() {
        // The Finder agent's registration follows whether a vault is in Finder; a launch without a window still
        // has to bring it up to date (the window's own `.task` does when there is one).
        Task { await FinderVaults.updateAgent() }
        guard MenuBarPreferences.showsItem else { return }
        loginItem.applyDefaultIfNeeded()
        #if !DEBUG
        // Development builds share the installed app's identifier: they ask only from Settings.
        Task {
            let hub = NotificationHub.shared
            await hub.refreshPermission()
            if hub.permission == .notAsked, fleet.settings.enabled { await hub.requestPermission() }
        }
        #endif
    }

    /// Where a clicked notification goes: the window comes forward at the place it was about.
    func follow(_ route: NotificationHub.Route) {
        switch route {
        case .node(let id):
            selectNode(id, section: .overview)
        case .pairAgain(let id):
            selectNode(id, section: .overview)
            if let node = node(withID: id), !node.pairing.isPaired || needsPairingAgain(id), isCredentialOwner {
                presentPairing(for: id)
            }
        case .finding(let id, let alert):
            if node(withID: id) != nil { open(alert, on: id) }
        case .syncConflicts(let id):
            selectNode(id, section: .syncConflicts)
        case .lockboxes(let id):
            selectNode(id, section: .lockboxes)
        case .shares(let id):
            selectNode(id, section: .shares)
        case .linkedServers:
            showAllNodes()
        case .recoveryKeys:
            showAllRecoveryKeys()
        case .update:
            Updates.shared.showPending()
            return
        }
        MainWindow.show()
    }

    // MARK: - Selection

    /// The opening page: this Mac's vaults and the servers at a glance (design/lite-node.md, step 10).
    func showHome() { show(.home) }

    func showAllNodes() { show(.overview) }

    func showCloud(_ section: CloudSection) {
        if cloudSection != section { cloudSection = section }
        show(.cloud)
    }

    /// A paired node's transport for the cloud's node reads and confirmations; nil without a session.
    func cloudTransport(for id: NodeID) -> (any NodeTransport)? {
        guard let sessions, sessions.session(for: id) != nil else { return nil }
        return SessionTransport { [weak sessions] in sessions?.session(for: id) }
    }

    func showThisMacVaults() { show(.thisMacVaults) }

    /// Recovery Keys across every node (the All Nodes variant; the notification's action).
    func showAllRecoveryKeys() { show(.recoveryKeys) }

    /// A page of no one server. The current server stays current (``ServerNavigation``).
    private func show(_ page: AllNodesPage) {
        if allNodesPage != page { allNodesPage = page }
        navigation.leave()
        isSwitcherOpen = false
    }

    /// Opens a node's page: `section` when the caller names one (a section row, a menu item, a notification about a
    /// section), else the page this run last showed for that node, else its Overview (``NodeSectionMemory``).
    func selectNode(_ id: NodeID, section: NodeSection? = nil) {
        guard node(withID: id) != nil else { return }
        // Chosen by its name: what another server had open on its Overview doesn't come along.
        if section == nil, selectedNodeID != id { (healthPage, healthTarget, inspectedFinding) = (.summary, nil, nil) }
        navigation.enter(id, section: section, order: nodes.map(\.id))
        isSwitcherOpen = false
    }

    /// A row of the sidebar or the switcher: a server by its name, or one of its pages as it opens by itself.
    func open(_ row: ServerRow) {
        if case .page(let id, let section) = row {
            if selectedNodeID != id { (healthPage, healthTarget, inspectedFinding) = (.summary, nil, nil) }
            selectNode(id, section: section)
        } else {
            selectNode(row.server)
        }
    }

    /// Node ▸ Switch Server…: the switcher's list, in a sidebar that shows.
    func openSwitcher() {
        guard navigation.entered != nil else { return }
        if columnVisibility == .detailOnly { toggleSidebar() }
        isSwitcherOpen = true
    }

    /// A click on the switcher. The press that closes the open list is the same click: it doesn't open it again.
    func clickSwitcher() {
        if isSwitcherOpen { isSwitcherOpen = false } else if Date.now.timeIntervalSince(switcherClosedAt) > 0.5 { openSwitcher() }
    }

    /// ⌘1…⌘9.
    func selectNode(atPosition position: Int) {
        guard nodes.indices.contains(position) else { return }
        selectNode(nodes[position].id)
    }

    /// Opens what an All Nodes alert is about: the node's Cost or Sync Conflicts section, or its Overview with the
    /// alert's health card in focus.
    func open(_ alert: NodeDigest.Alert, on id: NodeID) {
        switch alert.area {
        case .cost:
            selectNode(id, section: .cost)
        case .sync where alert.cardID.hasPrefix("sync"):
            selectNode(id, section: .syncConflicts)
        default:
            healthPage = .summary
            healthTarget = nil
            selectNode(id, section: .overview)
            inspect(HealthFindings.key(alert.code, alert.subject), on: id)
        }
    }

    func select(_ section: NodeSection) {
        guard let selectedNodeID else { return }
        selectNode(selectedNodeID, section: section)
    }

    func presentAddNode() {
        sheet = .addNode
    }

    /// The server key a pairing link named for this node, to refuse any other while pairing.
    func pairingHint(for id: NodeID) -> PairingHint? {
        pairingHints[id]
    }

    /// A `vaulthalla:` link opened from anywhere (untrusted): a place in Files, or pairing.
    func openLink(_ url: URL) {
        if FilesLink.claims(url) { openFilesLink(url) } else { openPairLink(url) }
    }

    /// Follows a `vaulthalla://files` link (untrusted; Finder's Open in Vaulthalla): the node's Files, where the vault,
    /// folder and selection are followed once the node's vault list is known (``FilesLinkResolver``). It only
    /// navigates. A node this Mac no longer has lands on All Nodes, with one alert.
    func openFilesLink(_ url: URL) {
        defer { MainWindow.show() }
        let link: FilesLink
        do {
            link = try FilesLink(url: url)
        } catch {
            filesLinkProblem = error.description
            return
        }
        guard let node = node(withID: link.vault.nodeID) else {
            showAllNodes()
            filesLinkProblem = FilesLinkResolver.nodeProblem(link, hasNode: false)
            return
        }
        Self.navigationLog.notice("Files link node=\(node.id.rawValue, privacy: .private(mask: .hash))")
        selectNode(node.id, section: .files)
        FilesWorkspaces.workspace(for: node, model: self).follow(link)
    }

    /// Opens a `vaulthalla://pair` link (untrusted): Add Node prefilled from it, or the node it names when this Mac
    /// already has it. A link that doesn't parse is explained, never half-used.
    func openPairLink(_ url: URL) {
        let link: PairLink
        do {
            link = try PairLink(url: url)
        } catch {
            pairLinkProblem = error.description
            return
        }
        guard isCredentialOwner else {
            pairLinkProblem = CredentialOwnershipError.notOwner(operation: "pair this Mac").description
            return
        }
        let known = link.endpoints.lazy.compactMap { self.existingNode(at: $0, serverNodeID: link.nodeID) }.first
            ?? existingNode(at: nil, serverNodeID: link.nodeID)
        if let known {
            selectNode(known.id, section: .overview)
            if !known.pairing.isPaired {
                pairingHints[known.id] = PairingHint(serverSPKISHA256: link.serverSPKISHA256, serverNodeID: link.nodeID)
                sheet = .pairing(known.id)
            }
            return
        }
        sheet = .addNodeFromLink(link)
    }

    func presentPairing(for id: NodeID) {
        sheet = .pairing(id)
    }

    func toggleSidebar() {
        withAnimation(Motion.move()) {
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
        }
    }

    /// The app menu can rebuild the split view even when its controls are unavailable.
    func resetWindowNavigation() {
        showHome()
        columnVisibility = .all
        navigationGeneration += 1
        Self.navigationLog.notice("Window navigation reset")
    }

    var nodePage: RestorableSelection.NodePage {
        guard !showsAllNodes else { return .allNodes }
        return restorableSelection.nodePage(availableSections: selectedNode.map(sections(for:)))
    }

    /// The window's navigation trail. Lines that matter after the fact are notices: info lines aren't kept on disk.
    static let navigationLog = Logger(subsystem: "sh.vaulthalla.app", category: "navigation")

    /// One line per window selection, with what the selected node has behind it (issue #156): its connection, whether
    /// it has a live session, a settled protocol and server data, and the page the window resolves to. A paired node
    /// selected without a live session is logged as an error.
    func logSelection(_ selection: RestorableSelection) {
        guard !selection.allNodes, let raw = selection.node else {
            Self.navigationLog.notice("Window selection all-nodes page=\(self.allNodesPage.rawValue, privacy: .public)")
            return
        }
        let id = NodeID(rawValue: raw)
        guard let node = node(withID: id) else {
            Self.navigationLog.error("Window selection names a node that isn't listed node=\(raw, privacy: .private(mask: .hash))")
            return
        }
        let hasSession = sessions?.session(for: id) != nil
        let data = queryStores[id].map { $0.hasAnswered ? "answered" : "waiting" } ?? "none"
        let facts = "section=\(selection.section.rawValue) page=\(pageName) status=\(status(for: node).label) "
            + "session=\(hasSession) protocol=\(nodeProtocols[id] == nil ? "unknown" : "settled") data=\(data) "
            + "active=\(isAppActive)"
        Self.navigationLog.notice("Window selection node=\(raw, privacy: .private(mask: .hash)) \(facts, privacy: .public)")
        if node.pairing.isPaired, sessions != nil, !hasSession {
            Self.navigationLog.error("Selected node is paired but has no live session node=\(raw, privacy: .private(mask: .hash))")
        }
    }

    /// The page the window resolves to, as the navigation log names it.
    var pageName: String {
        switch nodePage {
        case .allNodes: "all-nodes:\(allNodesPage.rawValue)"
        case .section(let section): section.rawValue
        case .unavailable(let section): "unavailable:\(section.rawValue)"
        }
    }

    /// The page that shows: its server and section, or which page of no server.
    var restorableSelection: RestorableSelection {
        var selection = navigation.selection
        if selection.allNodes, allNodesPage != .home {
            selection.page = allNodesPage.rawValue
            if allNodesPage == .cloud { selection.part = cloudSection.rawValue }
        }
        return selection
    }

    // MARK: The page the app opens on

    static let lastPageKey = "window.lastPage"

    /// The page that shows, down to the page of the Overview or the vault.
    var currentPage: RestorableSelection {
        var page = restorableSelection
        guard let server = navigation.entered else { return page }
        switch page.section {
        case .overview where healthPage != .summary: page.part = healthPage.rawValue
        case .vaults: page.part = vaultPage.flatMap { $0.node == server ? String($0.vaultID) : nil }
        default: break
        }
        return page
    }

    /// Opens the page the app was last on, before there is a window to show another. It is the app's own to remember: macOS hands a
    /// window's state back late, and with "Close windows when quitting an application" not at all. Home where there is nothing to
    /// go back to: no such page or server any more.
    private func openLastPage() {
        if let saved = defaults.string(forKey: Self.lastPageKey).flatMap(RestorableSelection.init(rawValue:)) { open(saved) }
        openedOn = currentPage
        keptPage = openedOn
    }

    private func open(_ saved: RestorableSelection) {
        guard navigation.restore(saved, among: nodes.map(\.id)) else {
            if !saved.allNodes { Self.navigationLog.notice("The last page's server is gone") }
            let page = saved.allNodes ? saved.page.flatMap(AllNodesPage.init) ?? .home : .home
            if page == .cloud, let section = saved.part.flatMap(CloudSection.init) { cloudSection = section }
            return show(isOffered(page) ? page : .home)
        }
        switch saved.section {
        case .overview: healthPage = saved.part.flatMap(HealthPage.init) ?? .summary
        case .vaults:
            vaultPage = saved.part.flatMap { Int64($0) }.flatMap { vault in
                navigation.entered.map { VaultPageFocus(node: $0, vaultID: vault, isLastPage: true) }
            }
        default: break
        }
    }

    /// Remembers the page that shows. The one the app opened on is no news: a list of servers that couldn't be read for once opens
    /// Home, and loses nothing.
    func keepPage() {
        let page = currentPage
        guard page != keptPage else { return }
        keptPage = page
        defaults.set(page.rawValue, forKey: Self.lastPageKey)
    }

    /// The server said what it has. The page the app opened on may be gone from it: Home then, unless somebody went on from there.
    private func leaveMissingPage(on id: NodeID) {
        guard navigation.entered == id, currentPage == openedOn, case .unavailable(let section) = nodePage, section != .audit else { return }
        Self.navigationLog.notice("The last page is gone from its server section=\(section.rawValue, privacy: .public)")
        showHome()
    }
}

extension AppModel {
    /// Whether this Mac has the page: some of them show only while something is switched on or linked.
    private func isOffered(_ page: AllNodesPage) -> Bool {
        switch page {
        case .home, .overview, .recoveryKeys: true
        case .cloud: cloud != nil
        case .thisMacVaults: thisMacVaults != nil
        }
    }
}

/// The pages that belong to no one node: Home, All Nodes' own, Vaulthalla Cloud's, and This Mac's (design/lite-node.md).
enum AllNodesPage: String, Hashable, Sendable {
    /// The opening page: this Mac's vaults and the servers at a glance (`HomeView`).
    case home
    case overview
    case recoveryKeys
    case cloud
    /// This Mac ▸ Vaults: the vaults this Mac holds itself (``AppModel/thisMacVaults``).
    case thisMacVaults
}
