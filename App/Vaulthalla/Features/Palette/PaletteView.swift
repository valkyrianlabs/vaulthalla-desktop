import SwiftUI
import VHCore
import VHHome

/// The palette: one field, what it finds, and what the keys do.
struct PaletteView: View {
    var palette: PaletteController

    @Environment(AppModel.self) private var model

    private static let field: CGFloat = 54, footer: CGFloat = 36, list: CGFloat = 416
    /// As tall as it gets.
    static let tallest = field + list + footer

    var body: some View {
        let isLocked = model.lock.isLocked
        VStack(spacing: 0) {
            search(isLocked)
            Rectangle().fill(Color.line).frame(height: 1)
            content(isLocked)
            Rectangle().fill(Color.line).frame(height: 1)
            PaletteFooter(palette: palette, isLocked: isLocked)
                .frame(height: Self.footer - 1)
        }
        .frame(width: PalettePanel.width)
        .background { Color.canvasRaised.overlay(Color.surface2) }
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.lineStrong, lineWidth: 1) }
        .background { shape.fill(Color.canvasRaised).shadow(color: .black.opacity(0.55), radius: 28, y: 14) }
        // It grows out of its top edge, where the field is; under Reduce Motion it is only there or not.
        .scaleEffect(palette.isOpen || Motion.isReduced ? 1 : 0.97, anchor: .top)
        .animation(palette.isOpen ? Motion.move(.quick) : Motion.move(.quick, .exit), value: palette.isOpen)
        .opacity(palette.isOpen ? 1 : 0)
        .animation(palette.isOpen ? Motion.fade(.instant) : Motion.fade(.quick, .exit), value: palette.isOpen)
        .padding(PalettePanel.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .font(.bodyText)
        .tint(.accentFill)
        .environment(\.colorScheme, .dark)
        .background { if palette.isOpen { PaletteSourceReader(palette: palette) } }
        .onChange(of: isLocked) { if palette.isOpen { (palette.typed = ""); palette.refill() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search and commands")
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.radiusPanel, style: .continuous) }

    private func search(_ isLocked: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: isLocked ? "lock.fill" : "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.fgSubtle)
                .frame(width: 20)
                .accessibilityHidden(true)
            PaletteField(text: Binding(get: { palette.typed }, set: { palette.typed = $0 }), prompt: "Search, jump or do something…",
                         move: palette.move(by:), choose: { palette.choose() }, cancel: palette.close)
        }
        .padding(.horizontal, 20)
        .frame(height: Self.field - 1)
    }

    @ViewBuilder
    private func content(_ isLocked: Bool) -> some View {
        Group {
            if isLocked {
                PaletteNote(symbol: "lock.fill", title: "Vaulthalla is locked", detail: "Press Return to unlock it and search.")
            } else if palette.sections.isEmpty {
                PaletteNote(symbol: nil, title: "Nothing is called “\(palette.typed.trimmingCharacters(in: .whitespaces))” here.",
                            detail: palette.holdsBackPeople ? "Files are searched inside their vault. People and groups show once they are unlocked."
                                : "Files are searched inside their vault.")
            } else {
                PaletteList(palette: palette)
            }
        }
        .frame(height: height(isLocked))
        .animation(Motion.move(.instant), value: height(isLocked))
    }

    private func height(_ isLocked: Bool) -> CGFloat {
        if isLocked || palette.sections.isEmpty { return 124 }
        return min(Self.list, PaletteList.height(of: palette.sections, hasNote: palette.connectionNote != nil))
    }
}

/// Follows what the app holds while the palette is open, apart from what is typed.
private struct PaletteSourceReader: View {
    var palette: PaletteController
    @Environment(AppModel.self) private var model
    /// From the turn after the palette opened, which took everything itself: the first frame doesn't gather it twice.
    @State private var isReading = false

    var body: some View {
        if isReading, !model.lock.isLocked {
            let source = model.paletteSource()
            Color.clear.onChange(of: source, initial: true) { _, now in palette.take(now) }
        } else {
            Color.clear.task { isReading = true }
        }
    }
}

extension PaletteController {
    /// Said above the list when no server can be reached, since what is missing would otherwise look like all there is.
    var connectionNote: String? {
        guard typed.isEmpty, !hasConnection else { return nil }
        return hasServers ? "No server is connected. What they hold shows once one is." : "No server yet. Add one, or go to a page of the app."
    }
}

private struct PaletteNote: View {
    var symbol: String?
    var title: String
    var detail: String

    var body: some View {
        VStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(.accentText).padding(.bottom, 4).accessibilityHidden(true) }
            Text(title).foregroundStyle(.fg).lineLimit(2)
            Text(detail).font(.secondaryText).foregroundStyle(.fgSubtle)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - What was found

private struct PaletteList: View {
    var palette: PaletteController

    @Namespace private var mark
    private static let row: CGFloat = 40, heading: CGFloat = 30, note: CGFloat = 34, edge: CGFloat = 8
    private enum Edge { case top }

    static func height(of sections: [PaletteIndex.Section], hasNote: Bool) -> CGFloat {
        sections.reduce(2 * edge + (hasNote ? note : 0)) { $0 + heading + CGFloat($1.hits.count) * row }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: Self.edge).id(Edge.top)
                    if let note = palette.connectionNote {
                        Label(note, systemImage: "bolt.horizontal.circle")
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(height: Self.note)
                    }
                    ForEach(palette.sections) { section in
                        Text(section.heading.title.uppercased())
                            .eyebrow()
                            .foregroundStyle(.fgFaint)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 5)
                            .frame(height: Self.heading, alignment: .bottomLeading)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityLabel(section.heading.title)
                        ForEach(section.hits) { hit in
                            PaletteRow(hit: hit, palette: palette, mark: mark).frame(height: Self.row).id(hit.id)
                        }
                    }
                    Color.clear.frame(height: Self.edge)
                }
                .padding(.horizontal, 8)
            }
            .scrollContentBackground(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: palette.keyMoves) {
                guard let selected = palette.selected else { return }
                // The first row brings its heading along.
                if selected == palette.sections.first?.hits.first?.id { proxy.scrollTo(Edge.top, anchor: .top) } else { proxy.scrollTo(selected) }
            }
            .onChange(of: palette.typed) { proxy.scrollTo(Edge.top, anchor: .top) }
        }
        // The keyboard stays in the field: what it moves to is said.
        .onChange(of: palette.selected) {
            guard palette.isOpen, let entry = palette.chosen else { return }
            AccessibilityNotification.Announcement([entry.title, entry.detail, entry.place].compactMap(\.self).joined(separator: ", ")).post()
        }
    }
}

private struct PaletteRow: View {
    var hit: PaletteIndex.Hit
    var palette: PaletteController
    var mark: Namespace.ID

    /// Where the pointer last was, on the screen: a list that moves under it chooses nothing.
    @State private var pointer: NSPoint?

    var body: some View {
        let entry = hit.entry
        let isSelected = palette.selected == entry.id
        HStack(spacing: 12) {
            icon(entry, isSelected)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(isSelected ? Color.fg : Color.fgMuted)
                .lineLimit(1)
                .layoutPriority(2)
            if let doing = palette.doing, doing.id == entry.id {
                PaletteProgress(doing: doing)
            } else if let detail = entry.detail {
                // Nothing rather than its first letter beside a long title.
                ViewThatFits(in: .horizontal) {
                    Text(detail)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .lineLimit(1)
                        .frame(minWidth: 72, idealWidth: 72, maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(width: 0, height: 1)
                }
            }
            if entry.detail == nil || palette.doing?.id == entry.id { Spacer(minLength: 8) }
            if let place = entry.place {
                Text(place)
                    .font(.secondaryText)
                    .foregroundStyle(.fgFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 190, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
            if let keys = entry.keys { Text(keys).font(.secondaryText).foregroundStyle(.fgFaint).accessibilityHidden(true) }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
                    .fill(Color.selection)
                    .overlay(alignment: .leading) { Capsule().fill(Color.accentFill).frame(width: 3, height: 18) }
                    .matchedGeometryEffect(id: "selected", in: mark)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { palette.choose(entry.id, second: NSEvent.modifierFlags.contains(.command)) }
        .onContinuousHover { phase in
            guard case .active = phase else { return pointer = nil }
            let now = NSEvent.mouseLocation
            if let pointer, pointer != now { palette.point(at: entry.id) }
            pointer = now
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { palette.choose(entry.id) }
    }

    /// The letters that were found stand out.
    private var title: AttributedString {
        var text = AttributedString(hit.entry.title)
        for range in hit.marks where range.upperBound <= text.characters.count {
            let from = text.characters.index(text.startIndex, offsetBy: range.lowerBound)
            let to = text.characters.index(from, offsetBy: range.count)
            text[from..<to].foregroundColor = .accentText
            text[from..<to].font = .bodyText.weight(.medium)
        }
        return text
    }

    @ViewBuilder
    private func icon(_ entry: PaletteEntry, _ isSelected: Bool) -> some View {
        if let tone = entry.tone {
            StatusSymbol(tone: tone.status, size: 14)
        } else {
            Image(systemName: entry.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSelected ? Color.accentText : Color.fgSubtle)
        }
    }
}

/// How something done in the palette itself goes, in its row.
private struct PaletteProgress: View {
    var doing: PaletteController.Doing

    var body: some View {
        switch doing {
        case .running: ProgressView().controlSize(.small)
        case .done(_, let words): line(words, .ok)
        case .failed(_, let words): line(words, .danger)
        }
    }

    private func line(_ words: String, _ tone: StatusTone) -> some View {
        HStack(spacing: 6) {
            StatusSymbol(tone: tone)
            Text(words).lineLimit(1).help(words)
        }
        .font(.secondaryText)
        .foregroundStyle(tone.color)
        .transition(.opacity)
    }
}

// MARK: - The keys

private struct PaletteFooter: View {
    var palette: PaletteController
    var isLocked: Bool

    var body: some View {
        HStack(spacing: 16) {
            if isLocked {
                keys(["↵"], "unlock")
            } else if let chosen = palette.chosen {
                keys(["↑", "↓"], "choose")
                keys(["↵"], chosen.kind == .action ? "do it" : "open")
                if let second = chosen.second { keys(["⌘", "↵"], second.label) }
            }
            Spacer(minLength: 0)
            keys(["esc"], "close")
        }
        .padding(.horizontal, 20)
        .accessibilityHidden(true)
    }

    private func keys(_ keys: [String], _ words: String) -> some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { key in
                Text(key)
                    .font(.eyebrowText)
                    .foregroundStyle(.fgMuted)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 19, minHeight: 18)
                    .background(.surface2, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.line, lineWidth: 1) }
            }
            Text(words).font(.secondaryText).foregroundStyle(.fgFaint).lineLimit(1).padding(.leading, 3)
        }
    }
}

extension PaletteEntry {
    /// The app's own sign for it.
    var symbol: String {
        switch target {
        case .home: "house"
        case .allNodes: "square.grid.2x2"
        case .allRecoveryKeys: NodeSection.recoveryKeys.systemImage
        case .thisMac: kind == .vault ? "lock.rectangle" : "internaldrive"
        case .cloud(let name): CloudSection(rawValue: name)?.systemImage ?? "cloud"
        case .server: "server.rack"
        case .page(_, let section): section.systemImage
        case .health(_, let name): HealthPage(rawValue: name)?.systemImage ?? NodeSection.overview.systemImage
        case .access(_, let page): page == .users ? "person" : page == .groups ? "person.3" : "shield"
        case .vault, .files, .browseLocal: "lock.rectangle"
        case .vaultTrends, .trend: "chart.xyaxis.line"
        case .finding, .remedy, .attention: "exclamationmark.circle"
        case .person: "person"
        case .group: "person.3"
        case .share: "link"
        case .settings(let pane):
            switch pane {
            case .general, .about: "gearshape"
            case .security: "lock.shield"
            case .notifications: "bell.badge"
            case .agents: "sparkles"
            case .onePassword: "key.horizontal"
            case .finder: "folder.badge.gearshape"
            }
        case .run(let action):
            switch action {
            case .lock: "lock"
            case .openSettings: "gearshape"
            case .unlockSensitive: "touchid"
            case .checkForUpdates, .refresh, .retryConnection: "arrow.clockwise"
            case .toggleSidebar: "sidebar.leading"
            case .reportProblem: "exclamationmark.bubble"
            case .recoverLocalVault: "arrow.uturn.backward.circle"
            case .localRoles: "lock.shield"
            case .linkServers, .acceptLink, .pair: "link"
            case .setupGuide: "list.bullet.clipboard"
            case .backUpKeys: "arrow.up.doc.on.clipboard"
            case .syncBucket: "arrow.triangle.2.circlepath"
            default: "plus"
            }
        }
    }
}

// MARK: - In the window

extension View {
    /// What the palette needs of the main window: its lists kept at hand, where the window goes, and the way to Settings.
    func hostsPalette() -> some View { modifier(PaletteHost()) }
}

private struct PaletteHost: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content
            .background { PaletteFreshness() }
            .onAppear { model.palette.openSettings = { openSettings() } }
            .onChange(of: model.paletteHere.place, initial: true) { _, place in model.palette.moved(to: place) }
            .onDisappear { model.palette.close() }
    }
}

/// ⌘K, in the View menu.
struct PaletteCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            Button("Search and Commands…", systemImage: "magnifyingglass") { model.palette.toggle() }
                .keyboardShortcut("k")
            Divider()
        }
    }
}
