import AppKit
import SwiftUI
import VHCore
import VHHome
import VHTransport

/// A sidebar row. Home and the pages that belong to no one server stand still; the servers' rows are ``ServerNavigation``'s:
/// every server, or the one that was entered, as the switcher, with its pages.
enum SidebarItem: Hashable {
    /// The opening page: this Mac's vaults and the servers at a glance.
    case home
    case allNodes
    /// Recovery Keys across every node.
    case allRecoveryKeys
    /// This Mac ▸ Vaults: the vaults this Mac holds itself, apart from the servers (design/lite-node.md).
    case thisMacVaults
    /// A pane of the top-level Vaulthalla Cloud section (it spans every server, unpaired ones too).
    case cloud(CloudSection)
    case server(ServerRow)
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    /// The row the arrow keys stand on while it isn't the page that shows: a server, or a page of one that is only looked at.
    @State private var cursor: SidebarItem?
    /// The switcher's row was scrolled out of sight: it stands at the top instead.
    @State private var isSwitcherAway = false
    /// How tall the sidebar is: a low window has no room for the name of the app it is in.
    @State private var height: CGFloat = 0
    @Environment(\.openSettings) private var openSettings
    @FocusState private var isListFocused: Bool
    /// Whether the list had the keyboard when it was last on screen.
    @State private var hadKeys = false

    private var navigation: ServerNavigation { model.navigation }
    private var isSwitching: Bool { navigation.arrival.map { $0.isSwitch && $0.isUnderWay() } ?? false }

    var body: some View {
        let rows = rows
        // The owner's order (design/lite-node.md, step 10): Home, then This Mac, then the Servers, then Vaulthalla Cloud.
        List(selection: selection) {
            if height > 660 {
                Brand()
                    .padding(.bottom, 8)
                    .selectionDisabled()
            }
            Label("Home", systemImage: "house")
                .modifier(shown(.home))

            // This Mac's own vaults, apart from the servers below; only with Desktop-held vaults on (off by default).
            if model.thisMacVaults != nil {
                Section {
                    Label("Vaults", systemImage: "internaldrive")
                        .modifier(shown(.thisMacVaults))
                } header: { SidebarHeading("This Mac") }
            }

            Section {
                Label("All Nodes", systemImage: "square.grid.2x2")
                    .modifier(shown(.allNodes))
                Label("Recovery Keys", systemImage: NodeSection.recoveryKeys.systemImage)
                    .recoveryKeysBadge()
                    .modifier(shown(.allRecoveryKeys))
                ForEach(listed(rows)) { entry in
                    if let heading = entry.heading {
                        SidebarHeading(heading)
                            .padding(.top, 8)
                            .selectionDisabled()
                            .moveDisabled(true)
                    } else if let node = model.node(withID: entry.row.server) {
                        serverRow(entry, node)
                    }
                }
                .onMove { from, to in
                    guard let move = ServerRow.move(from: from, to: to, in: rows) else { return }
                    model.moveNodes(fromOffsets: move.from, toOffset: move.to)
                }
                // Always under the nodes: the window's one place to add a node (also ⌘N, File ▸ Add Node…). In a server it is in
                // the switcher.
                if model.registryProblem == nil, navigation.entered == nil {
                    addNodeRow
                }
            } header: { SidebarHeading("Servers") }

            if model.cloud != nil {
                Section {
                    ForEach(CloudSection.allCases) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .modifier(shown(.cloud(section)))
                    }
                } header: { SidebarHeading("Vaulthalla Cloud") }
            }
        }
        .listStyle(.sidebar)
        // The other servers fold away and the chosen one's pages take their place. Only the rows move with it: the page beside
        // them has changed already. Another server's pages stand where the last one's did.
        .animation(isSwitching ? nil : Motion.travel(.slow), value: rows)
        // The arrow keys walk the pages from the start, and no toolbar button wears the focus ring at launch.
        .focused($isListFocused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .return, .space], phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
            return key(press.key)
        }
        .task { isListFocused = true }
        // Hidden, it gives the keys up; back, it takes them again when it had them.
        .onChange(of: isListFocused) { _, focused in
            if model.columnVisibility != .detailOnly { hadKeys = focused }
        }
        .onChange(of: model.columnVisibility) { old, new in
            guard old == .detailOnly, new != .detailOnly, hadKeys else { return }
            Task { isListFocused = true }
        }
        .onChange(of: shownItem) { cursor = nil }
        .onChange(of: rows) { _, rows in
            if case .server(let row) = cursor, !rows.contains(row) { cursor = nil }
        }
        .onChange(of: navigation.entered) { isSwitcherAway = false }
        // However it closed, the keys are the sidebar's again.
        .onChange(of: model.isSwitcherOpen) { _, open in if !open { Task { isListFocused = true } } }
        .vaulthallaSelection(cursor ?? shownItem, slides: true, isCursor: cursor != nil)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSwitcherAway, let node = navigation.entered.flatMap(model.node(withID:)) {
                SwitcherRow(node: node, anchorsList: true)
                    .onTapGesture { model.clickSwitcher() }
                    .contextMenu { contextMenu(for: node) }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.rail)
            }
        }
        .background { Color.rail.ignoresSafeArea() }
        // The list fills the column and never decides the window's minimum height, as the detail's page doesn't
        // (`fillsDetailColumn`, issue #156). Not clipped: the sidebar scrolls under the toolbar.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .onAppear { AppModel.navigationLog.notice("Sidebar appeared nodes=\(model.nodes.count, privacy: .public)") }
        .onDisappear { AppModel.navigationLog.notice("Sidebar disappeared") }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) { settingsRow }
        .safeAreaInset(edge: .bottom) {
            if let problem = model.registryProblem {
                RegistryProblemBanner(message: problem, fileURL: model.registryURL) { model.loadNodes() }
                    .padding(10)
            } else if !model.isCredentialOwner {
                ConsumerBanner(owner: model.credentialOwner)
                    .padding(10)
            }
        }
    }

    // MARK: The servers' rows

    private var rows: [ServerRow] {
        navigation.rows(model.nodes.map(\.id)) { id in model.node(withID: id).map(model.sections(for:)) ?? [] }
    }

    /// A row with what it is to the list: the pages of the entered server are the same rows whichever server that is, so a switch
    /// changes what they say and moves none of them.
    private struct Listed: Identifiable {
        enum ID: Hashable { case row(ServerRow), section(NodeSection), heading(NodeSection.Group) }
        var id: ID
        var row: ServerRow
        var position: Int
        /// Stands over the row's group instead of being the row.
        var heading: String?
    }

    private func listed(_ rows: [ServerRow]) -> [Listed] {
        var group: NodeSection.Group?
        return rows.enumerated().flatMap { position, row -> [Listed] in
            guard case .page(navigation.entered, let section) = row else { return [Listed(id: .row(row), row: row, position: position)] }
            let entry = Listed(id: .section(section), row: row, position: position)
            defer { group = section.group }
            guard section.group != group, let title = section.group.title else { return [entry] }
            return [Listed(id: .heading(section.group), row: row, position: position, heading: title), entry]
        }
    }

    @ViewBuilder
    private func serverRow(_ entry: Listed, _ node: Node) -> some View {
        let isEntered = navigation.entered == node.id
        Group {
            switch entry.row {
            case .server:
                Group {
                    if isEntered {
                        SwitcherRow(node: node, anchorsList: !isSwitcherAway)
                            .background { RowSight(isAway: $isSwitcherAway).accessibilityHidden(true) }
                            .takesClicks { model.clickSwitcher() }
                    } else {
                        ListedServerRow(node: node, isBrowsed: navigation.browsed == node.id) {
                            open(entry.row)
                        } browse: {
                            navigation.browse(node.id, $0)
                        }
                    }
                }
                .contextMenu { contextMenu(for: node) }
            case .page(_, let section):
                PageRow(section: section, node: node, isEntered: isEntered)
                    .lookedAt(!isEntered)
                    .modifier(Cascade(position: entry.position, moves: isEntered && navigation.arrival?.isSwitch == false
                        && navigation.arrival?.isUnderWay() == true))
                    .takesClicks { open(entry.row) }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { open(entry.row) }
            case .more:
                Label("More…", systemImage: "ellipsis")
                    .lookedAt(true)
                    .takesClicks { open(entry.row) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("All pages of \(node.displayName)")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { open(entry.row) }
            }
        }
        .modifier(shown(.server(entry.row)))
        .moveDisabled(isEntered || !entry.row.isServer)
    }

    /// Always in sight, under whatever the list holds.
    private var settingsRow: some View {
        Button { openSettings() } label: {
            Label("Settings", systemImage: "gearshape")
                .foregroundStyle(.fgMuted)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Settings (⌘,)")
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.rail)
        .overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 1).padding(.horizontal, 18) }
    }

    private var addNodeRow: some View {
        Button {
            model.presentAddNode()
        } label: {
            Label("Add Node…", systemImage: "plus.circle")
                .foregroundStyle(.accentText)
        }
        .buttonStyle(.plain)
        .selectionDisabled()
        .help("Add a Vaulthalla node (⌘N)")
    }

    @ViewBuilder
    private func contextMenu(for node: Node) -> some View {
        Button(model.preferences.isFavorite(node.id) ? "Remove from Favorites" : "Add to Favorites") {
            model.preferences.toggleFavorite(node.id)
        }
        Button(model.preferences.isMuted(node.id) ? "Turn Notifications On" : "Mute Notifications") {
            model.preferences.setMuted(!model.preferences.isMuted(node.id), for: node.id)
        }
        Divider()
        Button("Rename…") { model.nodePendingRename = node }
        if !node.pairing.isPaired || model.needsPairingAgain(node.id) {
            Button(node.pairing.isPaired ? "Pair Again…" : "Pair This Mac…") { model.presentPairing(for: node.id) }
        }
        Button("Copy Address") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.endpoint.description, forType: .string)
        }
        Divider()
        Button("Remove…", role: .destructive) { model.nodePendingRemoval = node }
    }

    // MARK: Keys and clicks

    /// The keys go with it at once, or the row that was clicked would be outlined for a moment.
    private func open(_ row: ServerRow) {
        cursor = nil
        model.open(row)
    }

    private func key(_ key: KeyEquivalent) -> KeyPress.Result {
        // They come by here on their way to the switcher's open list, too.
        guard !model.isSwitcherOpen, case .server(let row) = cursor ?? shownItem else { return .ignored }
        let step: ServerNavigation.Step? = switch key {
        case .leftArrow: navigation.step(.left, at: row)
        case .rightArrow: navigation.step(.right, at: row)
        default: navigation.step(.go, at: row)
        }
        switch step {
        case nil: return .ignored
        case .browse(let server, let unfolded): navigation.browse(server, unfolded)
        case .stand(let row): cursor = .server(row)
        case .enter: open(row)
        case .openSwitcher: model.openSwitcher()
        }
        return .handled
    }

    private var selection: Binding<SidebarItem?> {
        Binding(
            get: { cursor ?? shownItem },
            set: { item in
                guard let item, item != cursor ?? shownItem else { return }
                guard item != shownItem else { return cursor = nil }
                switch item {
                case .home: model.showHome()
                case .allNodes: model.showAllNodes()
                case .allRecoveryKeys: model.showAllRecoveryKeys()
                case .thisMacVaults: model.showThisMacVaults()
                case .cloud(let section): model.showCloud(section)
                case .server(let row):
                    // A server's name or a page that is looked at opens with the click itself (`takesClicks`), once it is one and
                    // not the start of a drag, or with Return: the arrow keys only walk over it.
                    if case .page(let id, let section) = row, navigation.opensOnArrival(row) {
                        model.selectNode(id, section: section)
                    } else {
                        cursor = item
                    }
                }
            }
        )
    }

    /// The row of the page that shows.
    private var shownItem: SidebarItem {
        switch model.nodePage {
        case .allNodes:
            switch model.allNodesPage {
            case .home: return .home
            case .recoveryKeys: return .allRecoveryKeys
            case .cloud: return model.cloud == nil ? .allNodes : .cloud(model.cloudSection)
            case .thisMacVaults: return model.thisMacVaults == nil ? .allNodes : .thisMacVaults
            case .overview: return .allNodes
            }
        case .unavailable:
            return navigation.entered.map { .server(.server($0)) } ?? .allNodes
        case .section(let section):
            return navigation.entered.map { .server(.page($0, section)) } ?? .allNodes
        }
    }

    private func shown(_ item: SidebarItem) -> ShownRow {
        ShownRow(item: item, isSelected: item == cursor ?? shownItem, isMarked: cursor != nil && item == shownItem)
    }
}

/// The small label over a group of rows.
private struct SidebarHeading: View {
    var words: String

    init(_ words: String) { self.words = words }

    var body: some View {
        Text(words.uppercased())
            .eyebrow()
            .foregroundStyle(.fgFaint)
            .accessibilityLabel(words)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Tags a row, and keeps the page that shows recognizable while the keys stand on another row.
private struct ShownRow: ViewModifier {
    var item: SidebarItem
    var isSelected: Bool
    var isMarked: Bool

    func body(content: Content) -> some View {
        Group {
            if isMarked {
                content.foregroundStyle(.accentText).accessibilityAddTraits(.isSelected)
            } else {
                content
            }
        }
        .labelStyle(RowLabel(isSelected: isSelected))
        .background { QuietRow().accessibilityHidden(true) }
        .tag(item)
    }

    /// The list makes its selected row bold and its symbol white by itself, but leaves both on the row before when the rows change
    /// in the same moment.
    private struct RowLabel: LabelStyle {
        var isSelected: Bool

        func makeBody(configuration: Configuration) -> some View {
            Label {
                configuration.title.fontWeight(isSelected ? .semibold : .regular)
            } icon: {
                configuration.icon.foregroundStyle(.accentText)
            }
        }
    }
}

private extension View {
    /// The whole row takes the click, as far as the selection reaches; a drag is none.
    func takesClicks(_ action: @escaping () -> Void) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded(action))
            .padding(.horizontal, -8)
    }

    /// A page under a server in the list: set in, on a line that starts at the server.
    func lookedAt(_ isLookedAt: Bool) -> some View {
        padding(.leading, isLookedAt ? 30 : 0)
            .overlay(alignment: .leading) {
                if isLookedAt { Rectangle().fill(Color.line).frame(width: 1).padding(.vertical, -6).padding(.leading, 18) }
            }
    }
}

/// A page of a server, with what it has to say once the server was entered. Looking at one asks it nothing.
private struct PageRow: View {
    var section: NodeSection
    var node: Node
    var isEntered: Bool

    var body: some View {
        if isEntered { telling } else { Label(section.title, systemImage: section.systemImage) }
    }

    private var telling: some View {
        Label {
            Text(section.title)
        } icon: {
            Image(systemName: section.systemImage).syncSign(section: section, node: node)
        }
        .syncBadge(section: section, node: node)
        .syncConflictsBadge(section: section, node: node)
        .healthBadge(section: section, node: node)
        .recoveryKeysBadge(section: section, node: node)
    }
}

/// The pages of a server that was just entered settle one after another (M2). A row that only scrolls in, or whose server was
/// switched, is simply there.
private struct Cascade: ViewModifier {
    private let delay: Double
    @State private var isSettled: Bool

    init(position: Int, moves: Bool) {
        delay = Double(max(position - 1, 0)) * 0.026
        _isSettled = State(initialValue: !moves || Motion.isStill)
    }

    func body(content: Content) -> some View {
        content
            .opacity(isSettled ? 1 : 0)
            .offset(y: isSettled ? 0 : 8)
            // Once it was drawn where it starts: in the same update it would only be there.
            .onAppear { if !isSettled { Task { withAnimation(Motion.travel(.slow)?.delay(delay)) { isSettled = true } } } }
    }
}

/// A server in the list: its name opens it, the arrow beside it unfolds what it has and opens nothing.
private struct ListedServerRow: View {
    var node: Node
    var isBrowsed: Bool
    var enter: () -> Void
    var browse: (Bool) -> Void

    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 2) {
            Button { browse(!isBrowsed) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.fgSubtle)
                    .rotationEffect(.degrees(isBrowsed ? 90 : 0))
                    .animation(Motion.travel(), value: isBrowsed)
                    .frame(width: 18, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The arrow keys do it from the row.
            .focusable(false)
            .help(isBrowsed ? "Hide what \(node.displayName) has" : "Look at what \(node.displayName) has")
            NodeRow(node: node, status: model.status(for: node), isCurrent: model.selectedNodeID == node.id,
                    incompatibility: model.incompatibility(for: node),
                    isFavorite: model.preferences.isFavorite(node.id),
                    standing: model.standing(of: node))
                .takesClicks(enter)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.displayName)
        .accessibilityValue(model.spokenStanding(of: node) + (isBrowsed ? ", expanded" : ", collapsed"))
        .accessibilityHint("Opens this server")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, enter)
        .accessibilityAction(named: isBrowsed ? "Hide Pages" : "Show Pages") { browse(!isBrowsed) }
    }
}

struct NodeRow: View {
    var node: Node
    var status: NodeConnectionStatus
    var isCurrent = false
    /// Set when the node runs a Vaulthalla this build shares no protocol version with: a small badge says so.
    var incompatibility: ProtocolMismatch?
    /// A favourite: listed first in the menu bar panel.
    var isFavorite = false
    /// What it found on itself: marked when somebody is asked for.
    var standing: ServerStanding?

    var body: some View {
        HStack(spacing: 10) {
            StatusSymbol(tone: status.tone, pulse: status.isTransitional)
                .help(status.label)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.displayName)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(node.endpoint.host)
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help("\(node.displayName)\n\(node.endpoint.description)")
            Spacer(minLength: 0)
            if let standing, standing.asksForSomeone, incompatibility == nil {
                StatusSymbol(tone: standing.tone.status, size: 12).help(standing.words ?? "")
            }
            if isFavorite {
                Image(systemName: "star.fill")
                    .font(.eyebrowText)
                    .foregroundStyle(.accentText)
                    .accessibilityLabel("Favorite")
            }
            if let incompatibility {
                IncompatibleBadge(mismatch: incompatibility)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(incompatibility == nil ? status.label : "\(status.label), incompatible")
    }
}

/// The sidebar's mark for a node this build can't work with: which side to update, the full sentence on hover.
private struct IncompatibleBadge: View {
    var mismatch: ProtocolMismatch

    var body: some View {
        Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
            .font(.secondaryText.weight(.semibold))
            .foregroundStyle(StatusTone.danger.color)
            .padding(.horizontal, 5)
            .frame(height: 18)
            .background(StatusTone.danger.soft, in: Capsule())
            .overlay { Capsule().strokeBorder(StatusTone.danger.line, lineWidth: 1) }
            .help(mismatch.message)
            .accessibilityLabel(mismatch.side == .desktopTooOld ? "Needs a newer Vaulthalla Desktop"
                : "Needs a newer Vaulthalla on the node")
    }
}

/// This app is a credential consumer: another process holds the lease (design/architecture.md §3).
private struct ConsumerBanner: View {
    var owner: CredentialLease.Holder?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Read-only", systemImage: "lock.fill")
                .font(.bodyText.weight(.semibold))
                .foregroundStyle(StatusTone.info.color)
            Text(ownerText + " manages this Mac's keys and saved nodes. This window shows them and takes over when it quits.")
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(StatusTone.info.soft, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(StatusTone.info.line)
        }
    }

    private var ownerText: String {
        guard let owner else { return "Another Vaulthalla process" }
        return "Another Vaulthalla process (\(owner.name), pid \(owner.pid))"
    }
}

private struct RegistryProblemBanner: View {
    var message: String
    var fileURL: URL
    var retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Saved nodes unavailable", systemImage: "exclamationmark.triangle.fill")
                .font(.bodyText.weight(.semibold))
                .foregroundStyle(StatusTone.warn.color)
            Text(message)
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
            Text("Vaulthalla won't overwrite the file. Fix or move it, then try again.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([fileURL]) }
                Button("Try Again", action: retry)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(StatusTone.warn.soft, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(StatusTone.warn.line)
        }
    }
}

#if DEBUG
#Preview("Sidebar") {
    NavigationSplitView {
        Sidebar()
    } detail: {
        Color.canvas
    }
    .environment(PreviewSamples.model(selecting: PreviewSamples.nodes[0].id))
    .preferredColorScheme(.dark)
    .frame(width: 900, height: 640)
}

#Preview("Sidebar, servers, one looked at") {
    let model = PreviewSamples.model()
    model.navigation.browse(PreviewSamples.nodes[1].id)
    return NavigationSplitView {
        Sidebar()
    } detail: {
        Color.canvas
    }
    .environment(model)
    .preferredColorScheme(.dark)
    .frame(width: 900, height: 640)
}
#endif
