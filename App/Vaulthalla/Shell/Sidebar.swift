import AppKit
import SwiftUI
import VHCore
import VHTransport

/// A sidebar row. Each node row discloses that node's pages beneath it, and only the current node's are ever open: the
/// highlight then sits on the current page, or on the node row while its pages are folded.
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
    case node(NodeID)
    /// One of a node's pages, under its row.
    case page(NodeID, NodeSection)
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    /// The mouse-down (`NSEvent.eventNumber`) a node-row click was last handled for: the selection change and the
    /// row's tap both report a click, and it must act once.
    @State private var handledClick: Int?
    @FocusState private var isListFocused: Bool
    /// Whether the list had the keyboard when it was last on screen.
    @State private var hadKeys = false

    var body: some View {
        // The owner's order (design/lite-node.md, step 10): Home, then This Mac, then the Servers, then Vaulthalla Cloud.
        List(selection: selection) {
            Label("Home", systemImage: "house")
                .tag(SidebarItem.home)

            // This Mac's own vaults, apart from the servers below; only with Desktop-held vaults on (off by default).
            if model.thisMacVaults != nil {
                Section("This Mac") {
                    Label("Vaults", systemImage: "internaldrive")
                        .tag(SidebarItem.thisMacVaults)
                }
            }

            Section("Servers") {
                Label("All Nodes", systemImage: "square.grid.2x2")
                    .tag(SidebarItem.allNodes)
                Label("Recovery Keys", systemImage: NodeSection.recoveryKeys.systemImage)
                    .recoveryKeysBadge()
                    .tag(SidebarItem.allRecoveryKeys)
                ForEach(model.nodes) { node in
                    DisclosureGroup(isExpanded: expanded(node.id)) {
                        ForEach(model.sections(for: node)) { section in
                            Label {
                                Text(section.title)
                            } icon: {
                                Image(systemName: section.systemImage).syncSign(section: section, node: node)
                            }
                                .syncBadge(section: section, node: node)
                                .syncConflictsBadge(section: section, node: node)
                                .healthBadge(section: section, node: node)
                                .recoveryKeysBadge(section: section, node: node)
                                .tag(SidebarItem.page(node.id, section))
                        }
                    } label: {
                        NodeRow(node: node, status: model.status(for: node), isCurrent: model.isCurrentNode(node.id),
                                incompatibility: model.incompatibility(for: node),
                                isFavorite: model.preferences.isFavorite(node.id))
                            .contentShape(Rectangle())
                            // A click on the row the list already has selected (a folded current node) changes no
                            // selection, so the row's own tap reopens it.
                            .simultaneousGesture(TapGesture().onEnded { clicked(node.id) })
                            .tag(SidebarItem.node(node.id))
                            .contextMenu { contextMenu(for: node) }
                    }
                }
                // Each element is one top-level row (its pages are nested in it), so the offsets are node indices;
                // `moveNodes` ignores any that aren't.
                .onMove { model.moveNodes(fromOffsets: $0, toOffset: $1) }
                // Always under the nodes: the window's one place to add a node (also ⌘N, File ▸ Add Node…).
                if model.registryProblem == nil {
                    addNodeRow
                }
            }

            if model.cloud != nil {
                Section("Vaulthalla Cloud") {
                    ForEach(CloudSection.allCases) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .tag(SidebarItem.cloud(section))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        // The arrow keys walk the pages from the start, and no toolbar button wears the focus ring at launch.
        .focused($isListFocused)
        .task { isListFocused = true }
        // Hidden, it gives the keys up; back, it takes them again when it had them.
        .onChange(of: isListFocused) { _, focused in
            if model.columnVisibility != .detailOnly { hadKeys = focused }
        }
        .onChange(of: model.columnVisibility) { old, new in
            guard old == .detailOnly, new != .detailOnly, hadKeys else { return }
            Task { isListFocused = true }
        }
        .vaulthallaSelection(selection.wrappedValue)
        .scrollContentBackground(.hidden)
        .background { Color.rail.ignoresSafeArea() }
        // The list fills the column and never decides the window's minimum height, as the detail's page doesn't
        // (`fillsDetailColumn`, issue #156). Not clipped: the sidebar scrolls under the toolbar.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .onAppear { AppModel.navigationLog.notice("Sidebar appeared nodes=\(model.nodes.count, privacy: .public)") }
        .onDisappear { AppModel.navigationLog.notice("Sidebar disappeared") }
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

    /// The node's disclosure: the triangle, ← and →, all through the model, so only the current node is ever open.
    private func expanded(_ id: NodeID) -> Binding<Bool> {
        Binding(
            get: { model.pagesExpanded(for: id) },
            set: { open in withAnimation(Motion.move()) { model.setPagesExpanded(open, for: id) } }
        )
    }

    /// A node row clicked: open it, or fold or reopen the current one. Acts once per click, whichever of the row's tap
    /// and the selection change reports it.
    private func clicked(_ id: NodeID) {
        guard let event = NSApp.currentEvent, Self.mouseEvents.contains(event.type) else { return }
        guard handledClick != event.eventNumber else { return }
        handledClick = event.eventNumber
        withAnimation(Motion.move()) { model.toggleNodePages(id) }
    }

    private static let mouseEvents: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseUp, .leftMouseDragged]

    private var selection: Binding<SidebarItem?> {
        Binding(
            get: { selectedItem },
            set: { item in
                guard item != selectedItem else { return }
                switch item {
                case .home: model.showHome()
                case .allNodes: model.showAllNodes()
                case .allRecoveryKeys: model.showAllRecoveryKeys()
                case .thisMacVaults: model.showThisMacVaults()
                case .cloud(let section): model.showCloud(section)
                case .node(let id): nodeRowSelected(id)
                case .page(let id, let section):
                    guard let node = model.node(withID: id), model.sections(for: node).contains(section) else { return }
                    model.selectNode(id, section: section)
                case nil: break
                }
            }
        )
    }

    private var selectedItem: SidebarItem {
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
            return model.selectedNodeID.map(SidebarItem.node) ?? .allNodes
        case .section(let section):
            guard let id = model.selectedNodeID else { return .allNodes }
            return model.nodePagesExpanded ? .page(id, section) : .node(id)
        }
    }

    /// The list moved its selection onto a node row: a click there toggles the node like the row's tap; the arrow keys
    /// fold the open node when they reach its row, and land on another node's row with its pages folded, so up and
    /// down keep walking the rows as shown.
    private func nodeRowSelected(_ id: NodeID) {
        if let event = NSApp.currentEvent, Self.mouseEvents.contains(event.type) {
            clicked(id)
        } else if model.isCurrentNode(id) {
            withAnimation(Motion.move()) { model.setPagesExpanded(false, for: id) }
        } else {
            withAnimation(Motion.move()) { model.focusNode(id) }
        }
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

    var body: some View {
        HStack(spacing: 10) {
            StatusSymbol(tone: status.tone, pulse: status.isTransitional)
                .help(status.label)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.displayName)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                Text(node.endpoint.host)
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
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

#Preview("Sidebar, node folded") {
    let model = PreviewSamples.model(selecting: PreviewSamples.nodes[0].id)
    model.setPagesExpanded(false, for: PreviewSamples.nodes[0].id)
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
