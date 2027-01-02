import SwiftUI
import VHContract
import VHCore
import VHIdentity
import VHNodes

/// The node's health once it's connected: the state in words, what needs attention and one row per check, or one of the
/// Runtime, Filesystem, Storage, Database and Activity pages behind them (switched in the toolbar); a finding opens beside any of
/// them. How this Mac reaches the node, its identity, its devices and the key backup are below, each behind its name.
/// Without access to stats, the health part shows a calm denied state; the rest still shows.
struct NodeOverviewView: View {
    var node: Node

    @Environment(AppModel.self) private var model
    /// The link whose failed operation the page shows by now: what it opens comes later than the page.
    @State private var failuresShown: UUID?
    /// How far the first page has scrolled under its picture.
    @State private var scroll = ArtScroll()

    var body: some View {
        let queries = model.liveQueries(for: node)
        ScrollViewReader { proxy in
            Group {
                if let queries, model.healthPage == .summary, !isDenied(queries) {
                    summary(queries)
                } else {
                    page(queries)
                }
            }
            .environment(\.failuresShown, $failuresShown)
            // One scroll to one place: a second one while the first still moves is sometimes lost.
            .task(id: Arrival(target: model.healthTarget?.id, failures: failuresShown)) {
                guard let target = model.healthTarget, let anchor = target.anchor else { return }
                let showsFailures = failuresShown == target.id
                // Let the page lay out (it may have just switched) before scrolling to its part. A failed operation is further down
                // in it, and there only once the server has answered; without an answer, the part itself will do.
                try? await Task.sleep(for: .milliseconds(target.operation == nil || showsFailures ? 180 : 1500))
                // A page that only now gets its first answers has nowhere to scroll to before them.
                for _ in 0..<40 where queries?.isFirstLoading == true { try? await Task.sleep(for: .milliseconds(100)) }
                guard !Task.isCancelled else { return }
                withAnimation(Motion.move(.slow)) {
                    if showsFailures { proxy.scrollTo(FailuresAnchor.failures, anchor: .top) } else { proxy.scrollTo(anchor, anchor: .top) }
                }
            }
        }
        .pageInspector(isShown: inspecting) {
            Group {
                if let queries, let inspected = model.inspectedFinding {
                    FindingInspector(inspected: inspected, node: node, queries: queries).environment(queries)
                } else {
                    Color.clear
                }
            }
        }
        .background {
            if node.pairing.isPaired, let queries { SetupGuideRefresher(queries: queries) }
        }
        // An area of an All Nodes card names the card it's about (`healthFocus`): open its part and mark what's behind it.
        .task(id: model.healthFocus) {
            guard let cardID = model.healthFocus else { return }
            model.healthFocus = nil
            model.openHealth(href: nil, cardID: cardID)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                HealthPagePicker(reading: queries.map(reading))
            }
        }
    }

    private struct Arrival: Equatable {
        var target, failures: UUID?
    }

    private var inspecting: Binding<Bool> {
        Binding(get: { model.inspectedFinding?.node == node.id }, set: { if !$0 { model.inspectedFinding = nil } })
    }

    /// Every health read needs the same permission: one calm state, not a page of refusals.
    private func isDenied(_ queries: NodeQueries) -> Bool {
        guard let error = HealthReading.overview(queries).error, case .denied = QueryProblem(error) else { return false }
        return true
    }

    // MARK: The first page

    private static let headerHeight: CGFloat = 184

    private func summary(_ queries: NodeQueries) -> some View {
        let reading = reading(queries)
        let overview = HealthReading.overview(queries)
        return ScrollView {
            ArtHeader(height: Self.headerHeight) {
                HealthHeader(reading: reading, node: node, query: overview)
            } backdrop: {
                // Grey and still while it loads and while the server doesn't answer.
                NodeArt(node: node, scroll: scroll, isLit: reading.headline != nil, isReachable: reading.isReachable)
            }
            VStack(alignment: .leading, spacing: Theme.stackSpacing + 8) {
                if reading.overview == nil, reading.isReachable, let error = reading.failure {
                    ProblemPanel(problem: QueryProblem(error), node: node, subject: "health") {
                        Task { await overview.refresh() }
                    }
                    guide(queries, .first)
                } else {
                    HealthSummary(reading: reading, node: node) { guide(queries, .first) }
                }
                ServerDetails(node: node, queries: queries)
                guide(queries, .last)
            }
            .padding([.horizontal, .bottom], Theme.pagePadding)
            .padding(.top, Theme.stackSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .follows(scroll, height: Self.headerHeight)
        .overlay(alignment: .top) { ScrolledHealthBar(reading: reading, node: node, scroll: scroll) }
        .observingHealth(queries)
        .environment(queries)
    }

    @ViewBuilder
    private func guide(_ queries: NodeQueries, _ place: SetupGuideOffer) -> some View {
        if node.pairing.isPaired { SetupGuidePanel(node: node, queries: queries, place: place) }
    }

    private func reading(_ queries: NodeQueries) -> HealthReading {
        HealthReading(queries, sync: model.syncFeed(for: node.id))
    }

    // MARK: The pages behind it

    private func page(_ queries: NodeQueries?) -> some View {
        let page = model.healthPage
        return NodePage(node: node, section: .overview, title: page == .summary ? nil : page.title,
                        subtitle: page == .summary ? nil : page.subtitle,
                        showsArt: page == .summary, isLit: queries != nil, healthPage: page == .summary ? nil : page) {
            if let queries {
                Group {
                    if isDenied(queries), let error = HealthReading.overview(queries).error {
                        ProblemPanel(problem: QueryProblem(error), node: node, subject: "health") {}
                    } else {
                        detail(page, queries, reading(queries))
                    }
                }
                .observingHealth(queries)
                .environment(queries)
            } else {
                NodeUnavailablePanel(node: node, section: .overview)
            }
            if page == .summary { ServerDetails(node: node, queries: queries, startsOpen: queries == nil) }
        }
    }

    @ViewBuilder
    private func detail(_ page: HealthPage, _ queries: NodeQueries, _ reading: HealthReading) -> some View {
        switch page {
        case .summary: EmptyView()
        case .runtime: RuntimeHealthPage(queries: queries, reading: reading)
        case .filesystem: FilesystemHealthPage(queries: queries, reading: reading)
        case .storage: StorageHealthPage(queries: queries, reading: reading)
        case .database: DatabaseHealthPage(queries: queries, reading: reading)
        case .activity: ActivityHealthPage(queries: queries, reading: reading)
        }
    }
}

/// The first page's answer once its header has scrolled away under the top edge.
private struct ScrolledHealthBar: View {
    var reading: HealthReading
    var node: Node
    var scroll: ArtScroll

    var body: some View {
        let isShown = scroll.collapse >= 1
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            if let headline = reading.headline {
                Image(systemName: headline.state.symbol).foregroundStyle(headline.state.tone.color).accessibilityHidden(true)
                Text(headline.title).foregroundStyle(.fg)
                // The marks below are more than the title counts.
                if let detail = headline.detail { Text(detail).font(.secondaryText).foregroundStyle(.fgSubtle) }
            }
            Spacer(minLength: 12)
            Text(node.displayName).font(.secondaryText).foregroundStyle(.fgSubtle)
        }
        .font(.groupTitle)
        .lineLimit(1)
        .padding(.horizontal, Theme.pagePadding)
        .frame(height: 44)
        .pinnedBar()
        .opacity(isShown ? 1 : 0)
        .animation(Motion.fade(.quick), value: isShown)
        .allowsHitTesting(isShown)
        // The header says it already, wherever the page is scrolled to.
        .accessibilityHidden(true)
    }
}

/// What there is to know about the server besides its health, each part behind its name with the one thing it comes to.
private struct ServerDetails: View {
    var node: Node
    var queries: NodeQueries?
    /// Without a connection, how this Mac tries to reach the node is the answer: it is open then.
    var startsOpen = false

    @Environment(AppModel.self) private var model
    @State private var connection: Bool?
    @State private var identity: Bool?
    @State private var devices = false
    @State private var backup: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("This server").font(.groupTitle).foregroundStyle(.fg)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            if node.pairing.isPaired {
                NamedDisclosure(title: "Connection", summary: route, systemImage: "network", isOpen: open($connection, startsOpen)) {
                    ConnectionPanel(node: node)
                }
            }
            NamedDisclosure(title: "Identity", summary: node.endpoint.description, systemImage: "server.rack",
                            isOpen: open($identity, startsOpen || !node.pairing.isPaired)) {
                NodeIdentityPanel(node: node, queries: queries)
            }
            if let queries, node.pairing.isPaired {
                NamedDisclosure(title: "Devices", summary: deviceLine(queries), systemImage: "laptopcomputer.and.iphone", isOpen: $devices) {
                    DevicesSummaryPanel(node: node, queries: queries)
                }
                let state = backupState(queries)
                NamedDisclosure(title: "Key backup", summary: state.text, systemImage: "key", isOpen: open($backup, state.needsLook)) {
                    if state.needsLook { StatusSymbol(tone: .warn, size: 13) }
                } content: {
                    KeyBackupPanel(node: node, queries: queries)
                }
            }
        }
        .environment(\.isNestedPanel, true)
        .task(id: queries.map(ObjectIdentifier.init)) {
            guard node.pairing.isPaired else { return }
            await queries?.keyBackupGrants().observe()
        }
    }

    private func open(_ choice: Binding<Bool?>, _ initially: Bool) -> Binding<Bool> {
        Binding(get: { choice.wrappedValue ?? initially }, set: { choice.wrappedValue = $0 })
    }

    /// "VPN, 23 ms", "Local network, connecting"
    private var route: String {
        guard let route = model.route(for: node.id) else { return model.status(for: node).label }
        let pace = route.isConnected ? route.rtt.map(ConnectionWords.milliseconds) : "connecting"
        return [Optional(ConnectionWords.routeLabel(route)), pace].compactMap(\.self).joined(separator: ", ")
    }

    private func deviceLine(_ queries: NodeQueries) -> String {
        guard let devices = PairingOffer.devices(queries).value?.devices else { return "Macs paired with your account" }
        let live = devices.filter { !$0.revoked }.count
        return "\(live) paired with your account"
    }

    private func backupState(_ queries: NodeQueries) -> (text: String?, needsLook: Bool) {
        switch queries.keyBackupGrantStatus {
        case .grant(let grant):
            let needs = switch grant.state {
            case .suspended, .inactive: true
            case .revoked(_, let why): why != .turnedOff
            case .active: false
            }
            return (KeyBackupGrantCopy.stateTitle(grant.state), needs)
        case .none: return ("Off", false)
        case .unsupported, .unknown: return (nil, false)
        }
    }
}

/// Switches the Overview between its summary and drill-downs (Activity Monitor's tabs). A page whose check has something wrong
/// says so in the corner of its segment: in the label it would widen all six, and the picker would fold away in a small window.
/// ⌥⌘1…6 from the View menu.
private struct HealthPagePicker: View {
    var reading: HealthReading?

    @Environment(AppModel.self) private var model

    var body: some View {
        Picker("Health", selection: page) {
            ForEach(HealthPage.allCases) { page in
                Label(page.title, systemImage: page.systemImage)
                    .accessibilityLabel(mark(page).map { "\(page.title), \($0.word)" } ?? page.title)
                    .tag(page)
            }
        }
        .pickerStyle(.segmented)
        .labelStyle(.titleOnly)
        .help("Overview pages")
        .fixedSize()
        .overlay {
            // The segments are all as wide as the widest.
            HStack(spacing: 0) {
                ForEach(HealthPage.allCases) { page in
                    Color.clear.overlay(alignment: .topTrailing) {
                        if let state = mark(page) {
                            Image(systemName: state.symbol)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(state.tone.color)
                                .padding(.top, 5)
                                .padding(.trailing, 1)
                        }
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var page: Binding<HealthPage> {
        Binding(get: { model.healthPage }, set: { model.openHealth($0) })
    }

    /// What is wrong with that page's check, or with a sync that the page shows.
    private func mark(_ page: HealthPage) -> HealthState? {
        let state = reading.flatMap { page.mark($0)?.state }
        return state == .critical || state == .warning ? state : nil
    }
}

/// The account's devices on the node, and "Pair Another Device…" when the node says this Mac's account may pair
/// devices (``PairingOffer``; the node enforces it). Opens the pairing sheet: the window, the requests, the code.
private struct DevicesSummaryPanel: View {
    var node: Node
    var queries: NodeQueries

    @Environment(AppModel.self) private var model
    @State private var pairing = false
    @State private var account: DevicePairingApproval.Account?

    var body: some View {
        let session = PairingOffer.session(queries)
        let devices = PairingOffer.devices(queries)
        let offer = PairingOffer.availability(node: node, status: model.status(for: node), queries: queries)
        Panel(title: "Devices", subtitle: "Macs paired with your account. Each acts as your account, with its permissions.") {
            VStack(alignment: .leading, spacing: 6) {
                Text(summary(devices))
                    .font(.secondaryText)
                    .foregroundStyle(.fgMuted)
                if let why = PairingOffer.explanation(offer, node: node.displayName) {
                    Text(why)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } actions: {
            HStack(spacing: 8) {
                Button("Show Devices") { model.selectNode(node.id, section: .devices) }
                    .controlSize(.small)
                if case .available(let who) = offer {
                    Button("Pair Another Device…") {
                        account = who
                        pairing = true
                    }
                    .controlSize(.small)
                    .help("Open a pairing window on \(node.displayName) and approve another Mac for \(who.name)")
                }
            }
        }
        .observing(session)
        .observing(devices)
        .vaulthallaSheet(isPresented: $pairing) {
            PairDeviceSheet(node: node, account: account)
        }
    }

    private func summary(_ query: NodeQuery<Ws.Device.List>) -> String {
        guard let devices = query.value?.devices else {
            return query.error == nil ? "Asking…" : "The node didn't list your devices."
        }
        let live = devices.filter { !$0.revoked }
        let owner = live.first?.userName ?? ""
        let whose = owner.isEmpty ? "your account" : owner
        return switch live.count {
        case 0: "No device is paired with \(whose)."
        case 1: "1 device is paired with \(whose)."
        default: "\(live.count) devices are paired with \(whose)."
        }
    }
}

/// Name, address, the Vaulthalla it runs (release and protocol, from `meta.hello`), its contract and this Mac's side
/// of the pairing.
private struct NodeIdentityPanel: View {
    var node: Node
    var queries: NodeQueries?

    @Environment(AppModel.self) private var model

    var body: some View {
        let settled = model.nodeProtocol(for: node.id)
        // A negotiated node reported its contract in the hello; others are asked (`meta.contract.get`).
        let contract = settled?.contract == nil ? queries?.query(Ws.Meta.Contract.Get.self) : nil
        Panel(title: "Node", subtitle: "Its identity, and the record Desktop keeps for it. Nothing here is secret.") {
            DefinitionList(items: details(contract: contract), monospacedValues: ["Address", "Device ID", "Server key"])
        } actions: {
            Button("Rename…") { model.nodePendingRename = node }
                .controlSize(.small)
        }
        .task(id: contract.map(ObjectIdentifier.init)) {
            await contract?.observe()
        }
    }

    /// The node record, what it runs once connected, and this Mac's side of the pairing.
    private func details(contract: NodeQuery<Ws.Meta.Contract.Get>?) -> [(term: String, value: String)] {
        let settled = model.nodeProtocol(for: node.id)
        var items: [(term: String, value: String)] = [
            ("Name", node.displayName),
            ("Address", node.endpoint.description),
        ]
        if node.pairing.isPaired {
            items.append(("Vaulthalla", Self.describe(settled, status: model.status(for: node))))
        }
        if let identity = settled?.contract {
            items.append(("Contract", Self.describe(identity)))
        } else if let contract {
            items.append(("Contract", Self.describe(contract)))
        }
        items.append(("Pairing", node.pairing.summary))
        items.append(("Connection", connection))
        if case .paired(let serverSPKI, let deviceID, let since) = node.pairing {
            items.append(("Device ID", Self.short(deviceID)))
            items.append(("Key", model.keyBackends[node.id]?.displayName
                ?? (model.needsPairingAgain(node.id) ? "Missing" : "Not found yet")))
            items.append(("Paired since", since.formatted(date: .long, time: .shortened)))
            items.append(("Server key", serverSPKI.shortFingerprint))
        }
        return items
    }

    /// "Vaulthalla 1.19.0 · protocol 1", "Vaulthalla 1.18 or earlier" (a legacy node, no `meta.hello`), the
    /// incompatible release and range with which side to update, or "—" until a connection settled it.
    private static func describe(_ settled: NodeProtocol?, status: NodeConnectionStatus) -> String {
        guard let settled else { return status == .online || status == .connecting ? "Asking…" : "—" }
        if let mismatch = settled.mismatch {
            return switch mismatch.side {
            case .desktopTooOld: "\(settled.productLabel), needs a newer Vaulthalla Desktop"
            case .serverTooOld: "\(settled.productLabel), needs a newer Vaulthalla on the node"
            case .unclear: "\(settled.productLabel), incompatible with this app"
            }
        }
        return settled.productLabel
    }

    /// "Version 3, same as this app" from the hello's contract identity.
    private static func describe(_ identity: NodeProtocol.ContractIdentity) -> String {
        let same = identity.matchesThisBuild
        return "Version \(identity.contractVersion), "
            + (same ? "same as this app" : "differs from this app's (\(identity.wsHash.prefix(8))…)")
    }

    /// "Version 2, same as this app" from `meta.contract.get` (a legacy node reports no release version).
    private static func describe(_ query: NodeQuery<Ws.Meta.Contract.Get>) -> String {
        if let value = query.value {
            let same = value.wsHash == WsContract.wsHash
            return "Version \(value.contractVersion), "
                + (same ? "same as this app" : "differs from this app's (\(value.wsHash.prefix(8))…)")
        }
        if let error = query.error {
            return QueryProblem(error) == .noAnswerYet ? "No answer yet" : "Not available"
        }
        return "Asking…"
    }

    private var connection: String {
        let label = model.status(for: node).label
        guard let reason = model.offlineReason(for: node.id) else { return label }
        return "\(label): \(reason)"
    }

    /// `3ac2baf6…8fc1`: enough to tell devices apart in the web console's list, which shows the same prefix.
    private static func short(_ id: String) -> String {
        id.count > 12 ? "\(id.prefix(8))…\(id.suffix(4))" : id
    }
}

#if DEBUG
#Preview("Online (preview data)") {
    let model = PreviewSamples.liveModel()
    NodeOverviewView(node: PreviewSamples.nodes[1])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 980, height: 900)
}

#Preview("No stats access (preview data)") {
    let model = PreviewSamples.liveModel()
    NodeOverviewView(node: PreviewSamples.nodes[3])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 980, height: 700)
}

#Preview("Unpaired") {
    NodeOverviewView(node: PreviewSamples.nodes[0])
        .environment(PreviewSamples.model(selecting: PreviewSamples.nodes[0].id))
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 860, height: 640)
}
#endif
