import AppKit
import SwiftUI
import VHCore
import VHHome

/// The entered server's row, which is how to go to another one: the list of servers opens from it.
struct SwitcherRow: View {
    var node: Node
    /// Whether the list opens from this one: the row, or the one that stands at the top while the row is out of sight.
    var anchorsList: Bool

    @Environment(AppModel.self) private var model

    var body: some View {
        let isOpen = anchorsList && model.isSwitcherOpen
        HStack(spacing: 8) {
            NodeRow(node: node, status: model.status(for: node), isCurrent: true,
                    incompatibility: model.incompatibility(for: node), isFavorite: model.preferences.isFavorite(node.id))
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.fgSubtle)
        }
        .foregroundStyle(.fg)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.canvasRaised, in: shape)
        .overlay { shape.strokeBorder(isOpen ? Color.accentFill : Color.line, lineWidth: 1) }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .popover(isPresented: Binding(get: { isOpen }, set: { if !$0, anchorsList { model.isSwitcherOpen = false } }), arrowEdge: .bottom) {
            SwitcherList()
        }
        .help("Switch to another server (⇧⌘K)\n\(node.displayName), \(node.endpoint.description)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Server switcher")
        .accessibilityValue("\(node.displayName), \(model.spokenStanding(of: node))")
        .accessibilityHint("Opens the list of servers")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.openSwitcher() }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous) }
}

/// Every server with its address, its connection and what it found on itself. What it does with the keys is ``ServerChoices``'s.
private struct SwitcherList: View {
    @Environment(AppModel.self) private var model
    @State private var choices = ServerChoices()
    /// Counts the moves made with the keys: only those scroll the list.
    @State private var keyMoves = 0

    private static let server: CGFloat = 48, page: CGFloat = 32, tallest: CGFloat = 380

    private var servers: [ServerChoices.Server] {
        model.nodes.map { .init(id: $0.id, name: $0.displayName, address: $0.endpoint.description, sections: model.sections(for: $0)) }
    }

    /// Where the pointer last was, on the screen: a list that opens or moves under it chooses nothing.
    @State private var pointer: NSPoint?

    var body: some View {
        let rows = choices.rows
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.fgSubtle).accessibilityHidden(true)
                PaletteField(text: $choices.typed, prompt: "Find a server", move: { move(by: $0) }, choose: { press(.go) },
                             cancel: { model.isSwitcherOpen = false }, label: "Find a server", size: 14, takesKeys: true,
                             across: { press($0 < 0 ? .left : .right) })
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(Color.line) }
            .padding(10)
            if rows.isEmpty {
                Text("No server is called “\(choices.typed)”.")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .lineLimit(2)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, minHeight: Self.server)
            } else {
                list(rows)
            }
            Rectangle().fill(Color.line).frame(height: 1).padding(.top, 8)
            HStack {
                Button("All Nodes", systemImage: "square.grid.2x2") { model.showAllNodes() }
                    .foregroundStyle(.fgMuted)
                Spacer()
                Button("Add Node…", systemImage: "plus") {
                    model.isSwitcherOpen = false
                    model.presentAddNode()
                }
                .foregroundStyle(.accentText)
                .disabled(model.registryProblem != nil)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .frame(height: 42)
        }
        .font(.bodyText)
        .frame(width: 340)
        .background { Color.canvasRaised.overlay(Color.surface2).ignoresSafeArea() }
        .onAppear {
            choices = ServerChoices(servers, current: model.selectedNodeID)
            #if DEBUG
            SwitcherPreview.change(&choices)
            #endif
        }
        .onChange(of: servers) { _, now in choices.take(now) }
        // The keyboard stays in the field: what it moves to is said.
        .onChange(of: choices.chosen) { _, row in
            if let row { AccessibilityNotification.Announcement(words(row)).post() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Servers")
    }

    private func list(_ rows: [ServerRow]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows, id: \.self) { row in
                        if let node = model.node(withID: row.server) { entry(row, node).id(row) }
                    }
                }
                .padding(.horizontal, 8)
                .animation(Motion.travel(.quick), value: rows)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(Self.tallest, rows.reduce(0) { $0 + ($1.isServer ? Self.server : Self.page) }))
            .onChange(of: keyMoves) { if let chosen = choices.chosen { proxy.scrollTo(chosen) } }
            .onAppear { if let chosen = choices.chosen { proxy.scrollTo(chosen) } }
        }
    }

    private func entry(_ row: ServerRow, _ node: Node) -> some View {
        let isCurrent = row.isServer && model.selectedNodeID == node.id
        return HStack(spacing: 8) {
            switch row {
            case .server:
                serverLine(node, isCurrent)
            case .page(_, let section):
                Label(section.title, systemImage: section.systemImage).padding(.leading, 24)
                Spacer(minLength: 0)
            case .more:
                Label("More…", systemImage: "ellipsis").padding(.leading, 24)
                Spacer(minLength: 0)
            }
        }
        .foregroundStyle(.fgMuted)
        .padding(.horizontal, 10)
        .frame(height: row.isServer ? Self.server : Self.page)
        .background {
            if choices.chosen == row { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).fill(Color.selection) }
        }
        .contentShape(Rectangle())
        .onTapGesture { open(row) }
        .onContinuousHover { phase in
            guard case .active = phase else { return }
            let now = NSEvent.mouseLocation
            if let pointer, pointer != now { choices.point(at: row) }
            pointer = now
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words(row))
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { open(row) }
        .accessibilityActions {
            if row.isServer {
                Button(choices.browsed == node.id ? "Hide Pages" : "Show Pages") { choices.browse(node.id, choices.browsed != node.id) }
            }
        }
    }

    @ViewBuilder
    private func serverLine(_ node: Node, _ isCurrent: Bool) -> some View {
        let status = model.status(for: node), standing = model.standing(of: node), isBrowsed = choices.browsed == node.id
        StatusSymbol(tone: status.tone, pulse: status.isTransitional).help(status.label)
        VStack(alignment: .leading, spacing: 1) {
            Text(node.displayName).foregroundStyle(isCurrent ? Color.accentText : Color.fg).fontWeight(isCurrent ? .semibold : .regular)
            Text(node.endpoint.description).font(.secondaryText).foregroundStyle(.fgSubtle)
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .help("\(node.displayName)\n\(node.endpoint.description)")
        Spacer(minLength: 4)
        // Out of reach, its last findings aren't current: how it stands is said instead.
        Text(standing.words ?? (status == .online ? "" : status.label))
            .font(.secondaryText)
            .foregroundStyle(standing.words == nil ? Color.fgSubtle : standing.tone.status.color)
            .lineLimit(1)
            .fixedSize()
        Image(systemName: "checkmark").foregroundStyle(.accentText).fontWeight(.semibold).opacity(isCurrent ? 1 : 0).frame(width: 14)
        Button { choices.browse(node.id, !isBrowsed) } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.fgSubtle)
                .rotationEffect(.degrees(isBrowsed ? 90 : 0))
                .frame(width: 20, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(isBrowsed ? "Hide what \(node.displayName) has" : "Look at what \(node.displayName) has")
    }

    private func words(_ row: ServerRow) -> String {
        guard let node = model.node(withID: row.server) else { return "" }
        switch row {
        case .server:
            return "\(node.displayName), \(node.endpoint.description), \(model.spokenStanding(of: node))"
                + (model.selectedNodeID == node.id ? ", current server" : "")
        case .page(_, let section): return "\(section.title), \(node.displayName)"
        case .more: return "All pages of \(node.displayName)"
        }
    }

    private func move(by step: Int) {
        choices.move(by: step)
        keyMoves += 1
    }

    @discardableResult
    private func press(_ key: ServerNavigation.Key) -> Bool {
        guard let step = choices.step(key) else {
            if key == .go { NSSound.beep() }
            return false
        }
        if case .enter = step, let row = choices.chosen { open(row) } else { keyMoves += 1 }
        return true
    }

    private func open(_ row: ServerRow) {
        model.isSwitcherOpen = false
        model.open(row)
    }
}

#if DEBUG
/// DEBUG only: `-VHDebugSwitcher` and `-VHDebugSwitcherBrowse` (DebugSnapshot).
private enum SwitcherPreview {
    static func change(_ choices: inout ServerChoices) {
        let defaults = UserDefaults.standard
        if let typed = defaults.string(forKey: "VHDebugSwitcher"), typed != "." { choices.typed = typed }
        if let position = defaults.string(forKey: "VHDebugSwitcherBrowse").flatMap({ Int($0) }), choices.servers.indices.contains(position) {
            choices.browse(choices.servers[position].id)
        }
    }
}
#endif

/// Behind the switcher's row: whether the list was scrolled until the row left the window's visible part.
struct RowSight: NSViewRepresentable {
    @Binding var isAway: Bool

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) { probe.report = { if isAway != $0 { isAway = $0 } } }

    final class Probe: NSView {
        var report: (Bool) -> Void = { _ in }
        private var watch: (any NSObjectProtocol)?
        private var isAway = false
        /// Where the list stood when that last changed: what the change itself moves is no scrolling.
        private var changedAt: CGFloat?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let watch { NotificationCenter.default.removeObserver(watch) }
            (watch, changedAt) = (nil, nil)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            clip.postsBoundsChangedNotifications = true
            watch = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.look() }
            }
            // After the row has its place.
            Task { [weak self] in self?.look() }
        }

        private func look() {
            guard let window, let clip = enclosingScrollView?.contentView else { return }
            let isNow = convert(bounds, to: nil).maxY > window.contentLayoutRect.maxY + 2, at = clip.bounds.minY
            guard isNow != isAway || changedAt == nil else { return }
            if let changedAt, abs(changedAt - at) < 1 { return }
            (isAway, changedAt) = (isNow, at)
            report(isNow)
        }
    }
}
