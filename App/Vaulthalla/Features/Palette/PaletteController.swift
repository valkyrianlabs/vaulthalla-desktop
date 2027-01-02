import AppKit
import SwiftUI
import VHContract
import VHCore
import VHHome
import VHNodes

/// The command palette: what was typed, what was found, which of it is chosen, and what becomes of the choice. What is listed for
/// whom and how it ranks are ``PaletteCatalog``'s and ``PaletteIndex``'s rules; nothing here asks a server while somebody types.
@Observable
final class PaletteController {
    /// How something that is done in the palette itself is going.
    enum Doing: Equatable {
        case running(String)
        case done(String, String)
        case failed(String, String)

        var id: String {
            switch self {
            case .running(let id), .done(let id, _), .failed(let id, _): id
            }
        }
    }

    private(set) var isOpen = false
    var typed = "" {
        didSet {
            guard typed != oldValue else { return }
            doing = nil
            search(keeping: nil)
        }
    }
    private(set) var sections: [PaletteIndex.Section] = []
    private(set) var selected: String?
    /// Counts the moves made with the keys: only those scroll the list.
    private(set) var keyMoves = 0
    private(set) var doing: Doing?
    /// What the page that opens is asked to do, such as to open its New Vault sheet (``SwiftUI/View/answersPalette(when:_:)``).
    var call: PaletteTarget?
    /// The pane Settings is asked to show.
    var settingsPane: SettingsPane?

    @ObservationIgnored weak var app: AppModel?
    /// Settings' window, which only a view can open.
    @ObservationIgnored var openSettings: () -> Void = {}
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var source = PaletteSource()
    @ObservationIgnored private var index = PaletteIndex()
    @ObservationIgnored private(set) var recents: PaletteRecents
    @ObservationIgnored private lazy var panel = PalettePanel(controller: self)
    /// Where the window went for the call under way: anywhere else, the call is over.
    @ObservationIgnored private var calledFrom: RestorableSelection?
    private static let recentsKey = "palette.recent"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        recents = PaletteRecents(defaults.stringArray(forKey: Self.recentsKey) ?? [])
    }

    private var hits: [PaletteIndex.Hit] { sections.flatMap(\.hits) }
    var chosen: PaletteEntry? { hits.first { $0.id == selected }?.entry }
    /// People and groups exist but aren't named until somebody unlocks them.
    var holdsBackPeople: Bool { source.isSensitiveShut }
    var hasServers: Bool { !source.servers.isEmpty }
    var hasConnection: Bool { source.servers.contains { $0.standing == .online } }

    // MARK: Open and closed

    /// ⌘K, and the menu item.
    func toggle() {
        if isOpen { return close() }
        MainWindow.show()
        // Right after a window was made it isn't among the app's yet.
        if MainWindow.window != nil { open() } else { Task { open() } }
    }

    func open() {
        // A sheet asks something of its own first.
        guard let window = MainWindow.window, window.attachedSheet == nil else { return NSSound.beep() }
        // What is chosen follows from what is found: cleared first, every row would be drawn anew.
        (typed, doing, call) = ("", nil, nil)
        refill()
        isOpen = true
        panel.show(over: window)
    }

    /// The keyboard goes back to where it was at once; what is left of the palette fades behind it.
    func close() {
        guard isOpen else { return }
        isOpen = false
        panel.hide()
    }

    /// Makes the panel ahead of its first use, with what there is to list, so that the first ⌘K is as quick as the next.
    func prepare() {
        guard !isOpen, let window = MainWindow.window else { return }
        refill()
        // Laid out as it will show, within this turn: nobody sees it open.
        isOpen = true
        panel.warm(under: window)
        isOpen = false
    }

    // MARK: What is found

    /// Takes what the app holds now: on opening, and whenever it changes while the palette is open.
    func refill() {
        guard let app, !app.lock.isLocked else {
            (source, index, sections, selected) = (PaletteSource(), PaletteIndex(), [], nil)
            return
        }
        take(app.paletteSource())
    }

    func take(_ source: PaletteSource) {
        guard source != self.source || index.isEmpty || !isOpen else { return }
        self.source = source
        index = PaletteIndex(PaletteCatalog.entries(source), recents: recents, here: app?.paletteHere ?? PaletteHere())
        // Opening, it starts at the best.
        search(keeping: isOpen ? selected : nil)
    }

    private func search(keeping kept: String?) {
        let found = index.search(typed)
        // The same again draws nothing anew.
        if found != sections { sections = found }
        let hits = hits
        // What was pointed at, for as long as it is there; else the best.
        selected = hits.contains { $0.id == kept } ? kept : hits.first?.id
    }

    // MARK: Choosing

    func move(by step: Int) {
        let ids = hits.map(\.id)
        guard !ids.isEmpty else { return }
        let at = selected.flatMap(ids.firstIndex(of:)) ?? (step > 0 ? -1 : 0)
        // One step goes round; a page stops at the end.
        let next = abs(step) == 1 ? (at + step + ids.count) % ids.count : min(max(at + step, 0), ids.count - 1)
        // Together: the list scrolls to what is chosen by then.
        withAnimation(Motion.move(.instant)) {
            selected = ids[next]
            keyMoves += 1
        }
    }

    func point(at id: String) {
        guard selected != id else { return }
        selected = id
    }

    /// Return and a click; `second`: with ⌘. An entry without a second thing to do does its only one.
    func choose(_ id: String? = nil, second: Bool = false) {
        guard let app else { return }
        if app.lock.isLocked {
            close()
            Task { if await app.lock.unlock() { open() } }
            return
        }
        guard let entry = hits.first(where: { $0.id == id ?? selected })?.entry else { return NSSound.beep() }
        selected = entry.id
        if case .running = doing { return }
        remember(entry.id)
        let target = second ? entry.second?.target ?? entry.target : entry.target
        if case .run(.syncBucket(let node, let vault, let bucket)) = target {
            Task { await sync(entry.id, node, vault, bucket) }
            return
        }
        close()
        call = nil
        app.follow(target)
        calledFrom = app.restorableSelection
    }

    /// Starts a sync with one bucket and says so in its row: there is no page to open for it.
    private func sync(_ id: String, _ node: NodeID, _ vault: Int64, _ bucket: Int64) async {
        guard let app, let record = app.node(withID: node), let queries = app.liveQueries(for: record) else { return }
        doing = .running(id)
        switch await queries.perform(Ws.Storage.Vault.Sync.self, .init(id: vault, remoteID: .value(bucket))) {
        case .success(let answer):
            queries.refreshBuckets()
            guard doing == .running(id) else { return }
            withAnimation(Motion.fade()) { doing = .done(id, answer.words) }
            try? await Task.sleep(for: .seconds(1.4))
            if doing?.id == id { close() }
        case .failure(let error):
            if doing == .running(id) { doing = .failed(id, error.message) }
        case .needsConfirmation(let request):
            if doing == .running(id) { doing = .failed(id, request.message) }
        }
    }

    // MARK: Where the window has been

    func remember(_ id: String) {
        guard recents.ids.first != id else { return }
        recents.note(id)
        defaults.set(recents.ids, forKey: Self.recentsKey)
    }

    /// The window shows another place: it is remembered, and a call nobody answered there is forgotten.
    func moved(to place: String?) {
        if let place { remember(place) }
        if call != nil, let app, calledFrom != app.restorableSelection { call = nil }
    }
}
