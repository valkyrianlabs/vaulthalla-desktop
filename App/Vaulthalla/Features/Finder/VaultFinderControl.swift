import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VHCore
import VHFinder
import VHReplica

// One vault's place in Finder, the same everywhere: a compact mark in the Vaults table, a section in the vault's
// inspector, a control beside Files' path bar, and menu items. Each reads ``FinderVaults/status(for:)``, which follows
// the system's own domains, never a stored selection.

/// What a vault's Finder controls act on.
struct VaultFinderTarget {
    var domain: VaultDomain
    var name: String
    /// Whether the vault may be added: active, browsable by this account, and the node connected.
    var canAdd: Bool

    init?(node: Node, vaultID: Int64, name: String, canAdd: Bool) {
        guard let domain = VaultDomain(node: node, vaultID: vaultID, vaultName: name) else { return nil }
        self.domain = domain
        self.name = name
        self.canAdd = canAdd
    }
}

/// Runs a vault's Finder actions; the removal goes through the screen's confirmation (``finderRemovalFlow()``).
@MainActor
struct VaultFinderActions {
    var finder: FinderVaults
    var target: VaultFinderTarget
    var signedIn: Bool
    var requestRemoval: FinderRemovalAction

    var status: FinderLinkStatus { finder.status(for: target.domain.id) }

    func title(_ action: FinderLinkStatus.Action) -> String {
        switch action {
        case .add: status == .removedOutside ? "Add to Finder Again" : "Add to Finder"
        case .addAgain: "Add Again"
        case .openApprovalSettings: "Allow in System Settings…"
        case .checkAgain: "Check Again"
        case .open: "Open in Finder"
        case .none: status.title
        }
    }

    func systemImage(_ action: FinderLinkStatus.Action) -> String {
        switch action {
        case .add: "folder.badge.plus"
        case .addAgain, .checkAgain: "arrow.clockwise"
        case .openApprovalSettings: "gearshape"
        case .open: "folder"
        case .none: "clock"
        }
    }

    func isEnabled(_ action: FinderLinkStatus.Action) -> Bool {
        switch action {
        case .add: signedIn && target.canAdd
        case .none: false
        default: true
        }
    }

    func help(_ action: FinderLinkStatus.Action) -> String {
        switch action {
        case .add where !target.canAdd: "This vault must be active and available to your account."
        case .add: "Add \(target.name) to Finder under Locations"
        case .addAgain: "Remove \(target.name) from Finder and add it again, so it comes up allowed"
        case .openApprovalSettings: "Turn on Vaulthalla in File Providers, then return here."
        case .checkAgain: "Check this vault's Finder status again."
        case .open: "Open \(target.name) in Finder"
        case .none: status.detail
        }
    }

    func perform(_ action: FinderLinkStatus.Action) {
        switch action {
        case .add:
            guard isEnabled(.add) else { return }
            Task { await finder.show(target.domain) }
        case .addAgain:
            guard let snapshot = finder.snapshot(for: target.domain.id) else { return }
            Task { await finder.addAgain(snapshot) }
        case .openApprovalSettings:
            FinderVaults.openApprovalSettings()
        case .checkAgain:
            Task { await finder.refresh() }
        case .open:
            Task { await finder.open(target.domain.id) }
        case .none:
            break
        }
    }

    /// "Remove from Finder…" for a domain, "Cancel Adding" for a selection that waits.
    var removeTitle: String {
        finder.snapshot(for: target.domain.id) == nil ? "Cancel Adding to Finder" : "Remove from Finder…"
    }

    func remove() {
        requestRemoval(target.domain.id, target.name)
    }
}

/// The Vaults table's compact Finder column: a mark per state, with the state in words for the tooltip and VoiceOver. In a
/// table's cell, so it is handed what it reads (`AccountHomePill` says why).
struct VaultFinderMark: View {
    var node: Node
    var vaultID: Int64
    var finder: FinderVaults

    var body: some View {
        if let id = VaultDomainID(nodeID: node.id, vaultID: vaultID) {
            FinderStatusMark(status: finder.status(for: id))
        }
    }
}

struct FinderStatusMark: View {
    var status: FinderLinkStatus
    var size: CGFloat = 13

    var body: some View {
        Image(systemName: Self.symbol(status.mark))
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(Self.color(status.mark))
            .help("\(status.title). \(status.detail)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Finder: \(status.title)")
    }

    static func symbol(_ mark: FinderLinkStatus.Mark) -> String {
        switch mark {
        case .linked: "checkmark.circle.fill"
        case .notLinked: "xmark.circle"
        case .working: "clock"
        case .attention: "exclamationmark.circle.fill"
        }
    }

    static func color(_ mark: FinderLinkStatus.Mark) -> Color {
        switch mark {
        case .linked: StatusTone.ok.color
        case .notLinked: .fgFaint
        case .working: .fgSubtle
        case .attention: StatusTone.warn.color
        }
    }
}

/// Finder items for a vault's context menu (the Vaults table).
struct VaultFinderMenuItems: View {
    var target: VaultFinderTarget

    @Environment(AppModel.self) private var model
    @Environment(\.finderRemoval) private var requestRemoval

    var body: some View {
        let actions = VaultFinderActions(finder: model.finderVaults, target: target, signedIn: model.sessions != nil,
                                         requestRemoval: requestRemoval)
        let primary = actions.status.primaryAction
        if primary != .none {
            Button(actions.title(primary)) { actions.perform(primary) }
                .disabled(!actions.isEnabled(primary))
        }
        if actions.status.canRemove {
            Button(actions.removeTitle) { actions.remove() }
        }
    }
}

/// The control beside Files' path bar and in its vault chooser: the state's first action, and a menu for the rest.
struct VaultFinderControl: View {
    var node: Node
    var vaultID: Int64
    var name: String
    var canAdd: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.finderRemoval) private var requestRemoval

    var body: some View {
        if let target = VaultFinderTarget(node: node, vaultID: vaultID, name: name, canAdd: canAdd) {
            let actions = VaultFinderActions(finder: model.finderVaults, target: target, signedIn: model.sessions != nil,
                                             requestRemoval: requestRemoval)
            let status = actions.status
            let primary = status.primaryAction
            Button(primary == .open ? "In Finder" : actions.title(primary), systemImage: actions.systemImage(primary)) {
                actions.perform(primary)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(!actions.isEnabled(primary))
            .help(primary == .none || primary == .open ? "\(status.title). \(status.detail)" : actions.help(primary))
            .contextMenu {
                if status == .linked {
                    Button("Make Alias…") { Task { await model.finderVaults.makeAlias(target.domain.id, name: name) } }
                }
                if status.canRemove {
                    Button(actions.removeTitle) { actions.remove() }
                }
            }
        }
    }
}

/// The vault inspector's Finder section: the state in words, add or remove, open, and the sidebar.
struct VaultFinderSection: View {
    var target: VaultFinderTarget

    @Environment(AppModel.self) private var model
    @Environment(\.finderRemoval) private var requestRemoval

    private var finder: FinderVaults { model.finderVaults }

    var body: some View {
        let actions = VaultFinderActions(finder: finder, target: target, signedIn: model.sessions != nil,
                                         requestRemoval: requestRemoval)
        let status = actions.status
        let primary = status.primaryAction
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                FinderStatusMark(status: status, size: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title)
                        .foregroundStyle(.fg)
                    Text(status.detail)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                    if let problem = finder.problem, status != .linked {
                        Text(problem)
                            .font(.secondaryText)
                            .foregroundStyle(.fgFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack(spacing: 8) {
                if primary != .none {
                    Button(actions.title(primary), systemImage: actions.systemImage(primary)) { actions.perform(primary) }
                        .disabled(!actions.isEnabled(primary))
                        .help(actions.help(primary))
                }
                if status.canRemove {
                    Button(actions.removeTitle) { actions.remove() }
                        .help("Take \(target.name) out of Finder. Its files stay on the server.")
                }
                if status == .removedOutside {
                    Button("Dismiss") { finder.dismissRemovedOutside(target.domain.id) }
                        .help("Show this vault as not in Finder")
                }
            }
            .controlSize(.small)
            if status == .linked {
                sidebar
            }
        }
    }

    /// What Desktop can do for Finder's sidebar, and what it can't.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sidebar")
                .font(.bodyText.weight(.medium))
                .foregroundStyle(.fgMuted)
            Text("Finder lists the vault under Locations while it's in Finder. Taking it out of Finder's sidebar only "
                + "hides it there; it stays in Finder. Show it again with Finder › Settings › Sidebar, or add it to "
                + "Favorites.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                VaultFavoritesDrag(domain: target.domain, finder: finder)
                Button("Make Alias…") { Task { await finder.makeAlias(target.domain.id, name: target.name) } }
                    .help("Save a Finder alias to the vault's folder")
            }
            .controlSize(.small)
            Text("macOS doesn't let apps add Favorites. Drag the vault into Favorites in a Finder window's sidebar, and "
                + "Finder adds it there.")
                .font(.secondaryText)
                .foregroundStyle(.fgFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
    }
}

// MARK: Removal

/// Asks the screen to take a vault out of Finder, with its confirmation. Its identity stays put across updates (it's
/// made once per ``finderRemovalFlow()``); outside one it does nothing.
struct FinderRemovalAction: Equatable, Sendable {
    let presenter: UUID?
    let ask: @MainActor @Sendable (VaultDomainID, String) -> Void

    init(presenter: UUID? = nil, ask: @escaping @MainActor @Sendable (VaultDomainID, String) -> Void = { _, _ in }) {
        self.presenter = presenter
        self.ask = ask
    }

    @MainActor func callAsFunction(_ id: VaultDomainID, _ name: String) { ask(id, name) }

    static func == (a: Self, b: Self) -> Bool { a.presenter == b.presenter }
}

extension EnvironmentValues {
    @Entry var finderRemoval = FinderRemovalAction()
}

extension View {
    /// Hosts "Remove from Finder" for the Finder controls below it: checks the system's pending set first, warns about
    /// changes that haven't uploaded (the person can cancel), removes keeping such changes aside, and says where
    /// they went.
    func finderRemovalFlow() -> some View {
        modifier(FinderRemovalFlow())
    }
}

private struct FinderRemovalFlow: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var action: FinderRemovalAction?
    @State private var asked: Asked?
    @State private var confirming: Request?
    @State private var kept: Kept?

    struct Asked: Equatable {
        var token = UUID()
        var id: VaultDomainID
        var name: String
    }

    struct Request: Identifiable {
        var id: VaultDomainID
        var name: String
        var notice: FinderRemovalNotice
    }

    struct Kept: Identifiable {
        var id = UUID()
        var name: String
        var url: URL
    }

    func body(content: Content) -> some View {
        content
            .environment(\.finderRemoval, action ?? FinderRemovalAction())
            .task {
                let binding = $asked
                if action == nil {
                    action = FinderRemovalAction(presenter: UUID()) { binding.wrappedValue = Asked(id: $0, name: $1) }
                }
            }
            .task(id: asked) {
                guard let asked else { return }
                await prepare(asked)
            }
            .confirmationDialog(confirming?.notice.title ?? "",
                                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                                presenting: confirming) { request in
                Button(request.notice.confirm, role: .destructive) { remove(request) }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text(request.notice.message)
            }
            .alert("Changes kept on this Mac", isPresented: Binding(get: { kept != nil }, set: { if !$0 { kept = nil } }),
                   presenting: kept) { kept in
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([kept.url]) }
                Button("OK", role: .cancel) {}
            } message: { kept in
                Text(FinderRemovalNotice.keptMessage(name: kept.name, path: kept.url.path(percentEncoded: false)))
            }
    }

    /// A selection still waiting has no domain and no files: it's just dropped. A domain is checked for changes that
    /// haven't uploaded before the confirmation shows.
    private func prepare(_ asked: Asked) async {
        let finder = model.finderVaults
        if finder.snapshot(for: asked.id) == nil {
            await finder.hide(asked.id)
        } else {
            let pending = await finder.pendingChanges(asked.id)
            guard !Task.isCancelled else { return }
            confirming = Request(id: asked.id, name: asked.name,
                                 notice: FinderRemovalNotice.make(name: asked.name, pending: pending))
        }
        if self.asked == asked { self.asked = nil }
    }

    private func remove(_ request: Request) {
        let finder = model.finderVaults
        Task {
            if let url = await finder.hide(request.id) { kept = Kept(name: request.name, url: url) }
        }
    }
}

// MARK: Favorites drag

/// Finder Favorites accepts the registered folder itself. Offer a link so dragging outside the sidebar does not
/// move the File Provider folder or make a copy of its contents.
private struct VaultFavoritesDrag: View {
    var domain: VaultDomain
    var finder: FinderVaults
    @State private var folder: URL?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "link")
                .foregroundStyle(folder == nil ? Color.fgFaint : Color.accentText)
            Text("Drag to Favorites")
                .font(.secondaryText)
                .foregroundStyle(folder == nil ? Color.fgFaint : Color.fgMuted)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
        // The whole pill is the drag source once Finder has the folder.
        .overlay {
            if let folder { FolderLinkDrag(url: folder, name: domain.displayName) }
        }
        .help(folder == nil ? "Finder hasn't made the vault's folder available yet."
              : "Drag \(domain.displayName) into Favorites in a Finder window's sidebar")
        .task(id: finder.snapshot(for: domain.id)) {
            folder = nil
            let resolved = await finder.folderURL(domain.id)
            guard !Task.isCancelled else { return }
            folder = resolved
        }
    }
}

private struct FolderLinkDrag: NSViewRepresentable {
    var url: URL
    var name: String

    func makeNSView(context: Context) -> LinkView {
        let view = LinkView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        return view
    }

    func updateNSView(_ view: LinkView, context: Context) {
        view.url = url
        view.toolTip = "Drag \(name) into Favorites in Finder"
        view.setAccessibilityLabel(view.toolTip)
    }

    final class LinkView: NSView, NSDraggingSource {
        var url: URL?
        private var dragging = false
        private var scopedURL: URL?

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {}

        override func mouseDragged(with event: NSEvent) {
            guard let url, !dragging else { return }
            dragging = true
            if url.startAccessingSecurityScopedResource() { scopedURL = url }
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: NSWorkspace.shared.icon(for: UTType.folder))
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
            -> NSDragOperation
        {
            context == .outsideApplication ? .link : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = nil
            dragging = false
        }
    }
}
