import AppKit
import QuickLookUI
import SwiftUI
import VHContract
import VHNodes
import VHTransport

/// Column view: the vault root down to the open folder, one column each, then the selected folder's contents or the
/// selected file's preview (``FileColumnLayout``). The open folder and its selection are the browser's own, so every
/// view shows the same place; clicking in another column opens that column's folder there, as in Finder. The open
/// folder's column is the screen's listing (filtered by the search field like the other views); the other columns keep
/// their own listings fresh.
struct FileColumnsBrowser: View {
    var queries: NodeQueries
    @Bindable var workspace: FilesWorkspace
    var vaultID: Int64
    var current: FolderContents
    var listing: NodeQuery<Ws.Fs.Dir.List>
    var actions: BrowserActions

    @State private var feeds = ColumnFeeds()

    var body: some View {
        let path = workspace.path
        let open = source(for: path, preferCurrent: true)
        let selected = workspace.selection.count == 1
            ? open?.items.first { workspace.selection.contains($0.id) } : nil
        let layout = FileColumnLayout(path: path, single: selected.map { (path: $0.path, isDirectory: $0.isDirectory) })
        let fed = layout.listedFolders.filter { $0 != path }
        let preview: FileItem? = if case .file = layout.trailing { selected } else { nil }
        FileColumnsView(columns: columns(layout, open: open), preview: preview,
                        selection: $workspace.selection, renameRequest: $workspace.renameRequest, vaultID: vaultID,
                        actions: actions, quickLook: workspace.quickLook, thumbnails: workspace.thumbnails,
                        renders: workspace.renders)
            .background {
                ForEach(fed, id: \.self) { folder in
                    ColumnFeed(listing: query(for: folder), contents: feeds.contents(for: folder), vaultID: vaultID,
                               folder: folder, sort: workspace.sort, showHidden: workspace.showHidden)
                }
            }
            // The open folder's last listing stays too: it fills its column while the screen's catches up.
            .onChange(of: layout.listedFolders) { _, folders in feeds.keep(Set(folders)) }
    }

    private func query(for folder: VaultPath) -> NodeQuery<Ws.Fs.Dir.List> {
        folder == workspace.path ? listing : queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: folder.rawValue))
    }

    /// What lists `folder` now: its own feed or the screen's listing, whichever already shows it. A column that just
    /// changed roles (an ancestor became the open folder, or the reverse) keeps its rows that way.
    private func source(for folder: VaultPath, preferCurrent: Bool) -> FolderContents? {
        // Read here (made if new) so this view redraws when the feed's rows arrive.
        let feed = feeds.contents(for: folder)
        let candidates = preferCurrent ? [current, feed] : [feed, current]
        return candidates.compactMap { $0 }.first { $0.shows(vaultID: vaultID, folder: folder) }
    }

    private func columns(_ layout: FileColumnLayout, open: FolderContents?) -> [FileColumn] {
        var made = layout.columns.map { column in
            column.highlighted == nil
                ? self.column(column.folder, source: open, highlighted: nil, role: .open,
                              filtered: open === current && !workspace.filter.isEmpty)
                : self.column(column.folder, source: source(for: column.folder, preferCurrent: false),
                              highlighted: column.highlighted, role: .ancestor, filtered: false)
        }
        if case .folder(let folder) = layout.trailing {
            made.append(column(folder, source: source(for: folder, preferCurrent: false), highlighted: nil,
                               role: .contents, filtered: false))
        }
        return made
    }

    private func column(_ folder: VaultPath, source: FolderContents?, highlighted: VaultPath?, role: FileColumn.Role,
                        filtered: Bool) -> FileColumn {
        let state: FileColumn.State
        let listing = query(for: folder)
        if source != nil {
            state = .ready(filtered: filtered)
        } else if let error = listing.error, listing.value == nil || ColumnFeed.blocks(error) {
            state = .failed(error.message)
        } else {
            state = .loading
        }
        return FileColumn(folder: folder, items: source?.items ?? [], source: source.map(ObjectIdentifier.init),
                          generation: source?.generation ?? -1, highlighted: highlighted, role: role, state: state)
    }
}

/// One column as ``FileColumnsView`` draws it.
struct FileColumn {
    enum Role {
        /// A folder on the way down to the open one, showing the next folder selected.
        case ancestor
        /// The open folder: its selection is the browser's.
        case open
        /// The selected folder's contents.
        case contents
    }

    enum State: Equatable {
        case loading
        case ready(filtered: Bool)
        case failed(String)
    }

    var folder: VaultPath
    var items: [FileItem]
    /// Which listing the rows came from and its generation: a change of either reloads the column.
    var source: ObjectIdentifier?
    var generation: Int
    var highlighted: VaultPath?
    var role: Role
    var state: State
}

/// The columns' own listings (every folder but the open one), mapped and sorted off the main actor like the screen's.
final class ColumnFeeds {
    private var byFolder: [VaultPath: FolderContents] = [:]

    func contents(for folder: VaultPath) -> FolderContents {
        if let existing = byFolder[folder] { return existing }
        let made = FolderContents()
        byFolder[folder] = made
        return made
    }

    func keep(_ folders: Set<VaultPath>) {
        byFolder = byFolder.filter { folders.contains($0.key) }
    }
}

/// Keeps one column's listing fresh and its rows computed.
struct ColumnFeed: View {
    var listing: NodeQuery<Ws.Fs.Dir.List>
    var contents: FolderContents
    var vaultID: Int64
    var folder: VaultPath
    var sort: FileSort
    var showHidden: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .observing(listing)
            .onChange(of: listing.updatedAt, initial: true) { update() }
            .onChange(of: listing.refreshError) { update() }
            .onChange(of: sort) { update() }
            .onChange(of: showHidden) { update() }
    }

    /// The node refused the folder or it is gone: its rows go, whatever was listed before.
    static func blocks(_ error: WsError) -> Bool {
        switch QueryProblem(error) {
        case .denied, .notFound: true
        default: false
        }
    }

    private func update() {
        let blocked = listing.refreshError.map(Self.blocks) ?? false
        contents.update(listing: blocked ? nil : listing.value, listedAt: listing.updatedAt, vaultID: vaultID,
                        folder: folder, sort: sort, filter: "", showHidden: showHidden)
    }
}

// MARK: - AppKit

/// The columns side by side in a horizontal scroll view (two-finger swipes scroll it sideways, the columns scroll up
/// and down), each an NSTableView with Finder's keys: ↑ ↓ move in the column, → opens the selected folder with its
/// first item selected, ← goes back to the enclosing folder.
struct FileColumnsView: NSViewRepresentable {
    var columns: [FileColumn]
    var preview: FileItem?
    @Binding var selection: Set<String>
    @Binding var renameRequest: VaultPath?
    var vaultID: Int64
    var actions: BrowserActions
    var quickLook: QuickLookController
    var thumbnails: ThumbnailStore
    var renders: ThumbnailStore

    static let columnWidth: CGFloat = 240
    static let previewWidth: CGFloat = 320
    /// The preview column's render: the node's 512 px thumbnail size, enough for its picture at 2x.
    static let previewSize = 512

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> BrowserScrollView {
        let coordinator = context.coordinator
        let scroll = BrowserScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.pages = { [weak coordinator] in coordinator?.actions }
        scroll.onTile = { [weak coordinator] in coordinator?.layoutColumns() }
        let strip = ColumnStripView()
        strip.coordinator = coordinator
        scroll.documentView = strip
        coordinator.scroll = scroll
        coordinator.strip = strip
        coordinator.apply(self)
        return scroll
    }

    func updateNSView(_ scroll: BrowserScrollView, context: Context) {
        context.coordinator.apply(self)
    }

    static func dismantleNSView(_ scroll: BrowserScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.view?.thumbnails.stop(ObjectIdentifier(coordinator))
        coordinator.view?.renders.stop(ObjectIdentifier(coordinator))
        coordinator.view = nil
        coordinator.cancelEditing()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject {
        weak var scroll: BrowserScrollView?
        weak var strip: ColumnStripView?
        var view: FileColumnsView?
        private(set) var controllers: [ColumnController] = []
        private lazy var previewPane = ColumnPreviewView(coordinator: self)
        private(set) var previewItem: FileItem?
        private var shape: [VaultPath] = []
        private var laying = false
        /// The path changed before the view had a size: scroll to the deepest column once it has one.
        private var scrollPending = false

        var actions: BrowserActions? { view?.actions }
        var openController: ColumnController? { controllers.first { $0.column?.role == .open } }

        func apply(_ view: FileColumnsView) {
            self.view = view
            guard let strip else { return }
            let hadFocus = focusIsInside
            while controllers.count > view.columns.count { controllers.removeLast().remove() }
            var reloaded = false
            for (index, column) in view.columns.enumerated() {
                if index == controllers.count {
                    let made = ColumnController(owner: self)
                    strip.addSubview(made.container)
                    controllers.append(made)
                }
                reloaded = controllers[index].update(column, index: index) || reloaded
            }
            showPreview(view.preview)
            layoutColumns()
            view.quickLook.keyTarget = openController?.table
            view.thumbnails.onChange = { [weak self] keys in self?.thumbnailsArrived(keys) }
            view.renders.onChange = { [weak self] keys in self?.rendersArrived(keys) }
            let shape = view.columns.map(\.folder) + (view.preview.map { [$0.path] } ?? [])
            let reshaped = shape != self.shape
            if reshaped {
                let first = self.shape.isEmpty
                self.shape = shape
                scrollToEnd(animated: !first)
                if hadFocus { focusOpenColumn() }
            }
            if reloaded || reshaped {
                DispatchQueue.main.async { [weak self] in self?.reportVisible() }
            }
            for controller in controllers { controller.startRequestedRename() }
        }

        private var focusIsInside: Bool {
            guard let scroll, let responder = scroll.window?.firstResponder as? NSView else { return false }
            return responder.isDescendant(of: scroll)
        }

        func focusOpenColumn() {
            guard let table = openController?.table, let window = table.window else { return }
            if window.firstResponder !== table { window.makeFirstResponder(table) }
        }

        /// The columns view just appeared (switched to from another view): keys go to the open column.
        func focusIfIdle() {
            if let table = openController?.table { BrowserFocus.claim(table) }
        }

        func cancelEditing() {
            for controller in controllers { controller.editor.cancel() }
        }

        // MARK: Layout

        func layoutColumns() {
            guard !laying, let scroll, let strip else { return }
            laying = true
            defer { laying = false }
            let height = scroll.contentSize.height
            let width = FileColumnsView.columnWidth
            for (index, controller) in controllers.enumerated() {
                controller.container.frame = NSRect(x: CGFloat(index) * width, y: 0, width: width, height: height)
            }
            let columnsWidth = CGFloat(controllers.count) * width
            var total = columnsWidth
            if previewItem != nil {
                let paneWidth = max(FileColumnsView.previewWidth, scroll.contentSize.width - columnsWidth)
                previewPane.frame = NSRect(x: columnsWidth, y: 0, width: paneWidth, height: height)
                total += paneWidth
            }
            let size = NSSize(width: max(total, scroll.contentSize.width), height: height)
            if strip.frame.size != size { strip.setFrameSize(size) }
            if scrollPending, scroll.contentSize.width > 0 {
                scrollPending = false
                scrollToEnd(animated: false)
            }
        }

        /// Brings the deepest column (and the preview) into view after the path changed.
        private func scrollToEnd(animated: Bool) {
            guard let scroll, let strip else { return }
            guard scroll.contentSize.width > 0 else {
                scrollPending = true
                return
            }
            let clip = scroll.contentView
            let x = max(0, strip.frame.width - clip.bounds.width)
            guard abs(clip.bounds.origin.x - x) > 0.5 else { return }
            let origin = NSPoint(x: x, y: clip.bounds.origin.y)
            if animated {
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0.2
                clip.animator().setBoundsOrigin(origin)
                scroll.reflectScrolledClipView(clip)
                NSAnimationContext.endGrouping()
            } else {
                clip.setBoundsOrigin(origin)
                scroll.reflectScrolledClipView(clip)
            }
        }

        // MARK: Preview

        private func showPreview(_ item: FileItem?) {
            guard let strip, let view else { return }
            if item == nil {
                if previewItem != nil { previewPane.removeFromSuperview() }
                previewItem = nil
                return
            }
            guard let item else { return }
            if previewPane.superview == nil { strip.addSubview(previewPane) }
            if previewItem?.contentSignature != item.contentSignature, item.hasThumbnail {
                view.renders.want([item], vaultID: view.vaultID, size: FileColumnsView.previewSize,
                                  owner: ObjectIdentifier(self))
            }
            previewItem = item
            previewPane.show(item, image: previewImage(for: item))
        }

        private func previewImage(for item: FileItem) -> (NSImage, Bool) {
            guard let view, item.hasThumbnail else { return (GalleryView.bigIcon(for: item), false) }
            if let render = view.renders.image(for: item, vaultID: view.vaultID, size: FileColumnsView.previewSize) {
                return (render, true)
            }
            if let thumbnail = view.thumbnails.image(for: item, vaultID: view.vaultID, size: FileGridView.thumbnailSize,
                                                     reusingSize: FileListView.thumbnailSize) {
                return (thumbnail, true)
            }
            return (GalleryView.bigIcon(for: item), false)
        }

        private func rendersArrived(_ keys: Set<String>) {
            guard let view, let item = previewItem,
                  keys.contains(ThumbnailStore.key(item, vaultID: view.vaultID, size: FileColumnsView.previewSize))
            else { return }
            previewPane.show(item, image: previewImage(for: item))
        }

        // MARK: Thumbnails

        func reportVisible() {
            guard let view else { return }
            let visible = controllers.flatMap(\.visibleItems)
            view.thumbnails.want(visible, vaultID: view.vaultID, size: FileListView.thumbnailSize,
                                 reusingSize: FileGridView.thumbnailSize, owner: ObjectIdentifier(self))
        }

        private func thumbnailsArrived(_ keys: Set<String>) {
            for controller in controllers { controller.refreshThumbnails(keys) }
            if let item = previewItem { previewPane.show(item, image: previewImage(for: item)) }
        }

        func image(for item: FileItem) -> NSImage {
            if item.hasThumbnail, let view,
               let image = view.thumbnails.image(for: item, vaultID: view.vaultID, size: FileListView.thumbnailSize,
                                                 reusingSize: FileGridView.thumbnailSize) {
                return image
            }
            return FileIcons.icon(for: item)
        }

        /// The selected folder's contents column, for → (its first item gets selected).
        func contentsColumn(after index: Int) -> ColumnController? {
            controllers.indices.contains(index + 1) && controllers[index + 1].column?.role == .contents
                ? controllers[index + 1] : nil
        }
    }
}

/// The columns' document view.
final class ColumnStripView: NSView {
    weak var coordinator: FileColumnsView.Coordinator?

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        coordinator?.focusIfIdle()
    }

    override func swipe(with event: NSEvent) {
        if !BrowserPages.swipe(event, actions: coordinator?.actions) { super.swipe(with: event) }
    }
}

// MARK: - One column

/// One column: its table, the separator on its right and a note when it's loading, empty or failed.
final class ColumnController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    weak var owner: FileColumnsView.Coordinator?
    let container = NSView()
    let scroll = BrowserScrollView()
    let table = ColumnTableView()
    private let note = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private(set) var column: FileColumn?
    private(set) var items: [FileItem] = []
    private var rows: [String: Int] = [:]
    private(set) var index = 0
    private var applying = false
    lazy var editor = BrowserRenameEditor(
        ended: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, let column else { return }
                update(column, index: index)
            }
        },
        commit: { [weak self] item, name in self?.owner?.actions?.commitRename(item, name) }
    )

    init(owner: FileColumnsView.Coordinator) {
        self.owner = owner
        super.init()
        table.controller = self
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsTypeSelect = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let name = NSTableColumn(identifier: ColumnCellView.identifier)
        name.resizingMask = .autoresizingMask
        table.addTableColumn(name)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked(_:))
        table.doubleAction = #selector(doubleClicked(_:))
        table.registerForDraggedTypes([.vaulthallaEntry, .fileURL])
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.draggingDestinationFeedbackStyle = .regular
        table.addGestureRecognizer(BrowserRenameGesture(
            nameAt: { [weak self] point in self?.namePath(at: point) },
            isSelected: { [weak self] path in
                self?.column?.role == .open && self?.selectedItems.map(\.path) == [path]
            },
            request: { [weak self] path in self?.owner?.view?.renameRequest = path }
        ))

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.passesSidewaysScrolls = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)

        let separator = NSBox()
        separator.boxType = .separator
        note.font = .systemFont(ofSize: 11)
        note.textColor = .tertiaryLabelColor
        note.alignment = .center
        note.maximumNumberOfLines = 3
        note.lineBreakMode = .byWordWrapping
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for subview in [scroll, separator, note, spinner] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: separator.leadingAnchor),
            separator.topAnchor.constraint(equalTo: container.topAnchor),
            separator.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.widthAnchor.constraint(equalToConstant: 1),
            note.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            note.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            note.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -24),
            spinner.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    func remove() {
        NotificationCenter.default.removeObserver(self)
        editor.cancel()
        container.removeFromSuperview()
    }

    var selectedItems: [FileItem] {
        table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0] : nil }
    }

    var visibleItems: ArraySlice<FileItem> {
        items[visibleFileRows(table.rows(in: table.visibleRect), count: items.count)]
    }

    func item(at point: NSPoint) -> FileItem? {
        let row = table.row(at: point)
        return items.indices.contains(row) ? items[row] : nil
    }

    /// Shows `column`; true when its rows were reloaded.
    @discardableResult
    func update(_ column: FileColumn, index: Int) -> Bool {
        self.index = index
        let previous = self.column
        self.column = column
        applying = true
        defer { applying = false }
        let moved = previous?.folder != column.folder
        var reloaded = false
        if previous == nil || moved || previous?.source != column.source || previous?.generation != column.generation
            || previous?.state != column.state, !editor.isEditing {
            items = column.items
            rows = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            table.reloadData()
            if moved { table.scroll(.zero) }
            reloaded = true
        }
        let wanted: IndexSet = switch column.role {
        case .open: IndexSet(owner?.view?.selection.compactMap { rows[$0] } ?? [])
        case .ancestor: column.highlighted.flatMap { rows[$0.rawValue] }.map { IndexSet(integer: $0) } ?? []
        case .contents: []
        }
        if table.selectedRowIndexes != wanted {
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            if let first = wanted.first { table.scrollRowToVisible(first) }
        }
        switch column.state {
        case .loading:
            note.isHidden = true
            spinner.startAnimation(nil)
        case .failed(let message):
            spinner.stopAnimation(nil)
            note.stringValue = "Couldn't list this folder.\n\(message)"
            note.isHidden = false
        case .ready(let filtered):
            spinner.stopAnimation(nil)
            note.stringValue = filtered ? "No matches" : "Empty"
            note.isHidden = !items.isEmpty
        }
        return reloaded
    }

    // MARK: Data

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let item = items[row]
        let cell = (tableView.makeView(withIdentifier: ColumnCellView.identifier, owner: nil) as? ColumnCellView)
            ?? ColumnCellView()
        cell.show(item, image: owner?.image(for: item) ?? FileIcons.icon(for: item),
                  updateName: !(cell.textField.map { editor.isEditing($0) } ?? false))
        return cell
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        items.indices.contains(row) ? items[row].name : nil
    }

    func refreshThumbnails(_ keys: Set<String>) {
        guard let view = owner?.view else { return }
        for row in visibleFileRows(table.rows(in: table.visibleRect), count: items.count) {
            let item = items[row]
            let small = ThumbnailStore.key(item, vaultID: view.vaultID, size: FileListView.thumbnailSize)
            let large = ThumbnailStore.key(item, vaultID: view.vaultID, size: FileGridView.thumbnailSize)
            guard keys.contains(small) || keys.contains(large),
                  let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ColumnCellView else { continue }
            cell.imageView?.image = owner?.image(for: item)
        }
    }

    @objc private func scrolled(_ notification: Notification) { owner?.reportVisible() }

    // MARK: Selection

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying, let column, let owner, let view = owner.view else { return }
        let selected = selectedItems
        switch column.role {
        case .open:
            view.selection = Set(selected.map(\.id))
            view.quickLook.update(selected, vaultID: view.vaultID)
        case .ancestor, .contents:
            // A click in another column opens that column's folder with the clicked item selected.
            let clicked = items.indices.contains(table.clickedRow) ? items[table.clickedRow] : selected.first
            view.actions.reveal(column.folder, clicked?.path)
            view.quickLook.update(clicked.map { [$0] } ?? [], vaultID: view.vaultID)
        }
    }

    /// A click on the folder already shown selected on the way down (no selection change): its column opens there.
    @objc private func clicked(_ sender: NSTableView) {
        guard let column, column.role == .ancestor, let highlighted = column.highlighted,
              items.indices.contains(sender.clickedRow), items[sender.clickedRow].path == highlighted else { return }
        owner?.actions?.reveal(column.folder, highlighted)
    }

    @objc private func doubleClicked(_ sender: NSTableView) {
        let row = sender.clickedRow
        guard items.indices.contains(row), let column, let actions = owner?.actions else { return }
        let item = items[row]
        if column.role != .open { actions.reveal(column.folder, item.path) }
        actions.open(item)
    }

    /// →: into the selected folder, its first item selected. Nothing for a file, several items or an empty folder.
    func enter() {
        guard let column, column.role == .open, let owner, let actions = owner.actions,
              selectedItems.count == 1, let folder = selectedItems.first, folder.isDirectory else { return }
        let contents = owner.contentsColumn(after: index)
        switch contents?.column?.state {
        case .ready:
            guard let first = contents?.items.first else { return }
            actions.reveal(folder.path, first.path)
        default:
            actions.reveal(folder.path, nil)
        }
    }

    /// ←: the enclosing folder, with this one selected.
    func leave() {
        guard let column, column.role == .open, !column.folder.isRoot else { return }
        owner?.actions?.parent()
    }

    // MARK: Rename

    func startRequestedRename() {
        guard table.window != nil, let request = owner?.view?.renameRequest, request.parent == column?.folder,
              rows[request.rawValue] != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.beginRename(request) }
    }

    private func beginRename(_ request: VaultPath) {
        guard let view = owner?.view, view.renameRequest == request, let row = rows[request.rawValue] else { return }
        table.scrollRowToVisible(row)
        table.layoutSubtreeIfNeeded()
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ColumnCellView,
              let field = cell.textField, editor.start(item: items[row], field: field) else { return }
        if view.renameRequest == request { view.renameRequest = nil }
    }

    func namePath(at point: NSPoint) -> VaultPath? {
        let row = table.row(at: point)
        guard items.indices.contains(row),
              let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ColumnCellView,
              let field = cell.textField, !editor.isEditing(field) else { return nil }
        let hit = field.convert(point, from: table)
        guard field.bounds.contains(hit), hit.x <= field.intrinsicContentSize.width else { return nil }
        return items[row].path
    }

    // MARK: Drag out

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard items.indices.contains(row), let view = owner?.view else { return nil }
        return EntryPromiseProvider(item: items[row], vaultID: view.vaultID, download: view.actions.promiseDownload)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        BrowserDragKeeper.keep([tableView, self], for: session)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                   operation: NSDragOperation) {
        BrowserDragKeeper.release(session)
    }

    // MARK: Drop in

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard let column, let view = owner?.view else { return [] }
        var target = column.folder
        if dropOperation == .on, items.indices.contains(row), items[row].isDirectory {
            target = items[row].path
        } else {
            tableView.setDropRow(-1, dropOperation: .on)
        }
        if let paths = BrowserDrop.entries(info.draggingPasteboard, vaultID: view.vaultID) {
            return BrowserDrop.operation(moving: paths, into: target, copy: BrowserDrop.isCopyModifierDown)
        }
        return BrowserDrop.fileURLs(info.draggingPasteboard).isEmpty ? [] : .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let column, let view = owner?.view else { return false }
        let target = dropOperation == .on && items.indices.contains(row) && items[row].isDirectory
            ? items[row].path : column.folder
        if let paths = BrowserDrop.entries(info.draggingPasteboard, vaultID: view.vaultID) {
            let copy = BrowserDrop.isCopyModifierDown
            guard !BrowserDrop.operation(moving: paths, into: target, copy: copy).isEmpty else { return false }
            view.actions.dropEntries(paths, target, copy)
            return true
        }
        let urls = BrowserDrop.fileURLs(info.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        view.actions.dropFiles(urls, target)
        return true
    }
}

/// A column's table: Finder's column keys, the context menu, force click and Quick Look panel control.
final class ColumnTableView: NSTableView {
    weak var controller: ColumnController?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.startRequestedRename()
    }

    override func keyDown(with event: NSEvent) {
        guard let controller else { return super.keyDown(with: event) }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags.isEmpty, event.keyCode == 124 { return controller.enter() }
        if flags.isEmpty, event.keyCode == 123 { return controller.leave() }
        if controller.column?.role == .open,
           BrowserKeys.handle(event, actions: controller.owner?.actions, selected: { controller.selectedItems }) {
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let controller, let column = controller.column, let actions = controller.owner?.actions else { return nil }
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        let item = controller.items.indices.contains(row) ? controller.items[row] : nil
        guard column.role == .open else {
            // Another column: its folder opens first, so the menu acts there.
            actions.reveal(column.folder, item?.path)
            return actions.menu(item.map { [$0] } ?? [])
        }
        if row >= 0, !selectedRowIndexes.contains(row) {
            selectRowIndexes([row], byExtendingSelection: false)
        } else if row < 0 {
            deselectAll(nil)
        }
        return actions.menu(row < 0 ? [] : controller.selectedItems)
    }

    /// Force click (or the person's Look Up gesture) on a file: Quick Look; on the name it renames instead.
    override func quickLook(with event: NSEvent) {
        guard let controller, let column = controller.column else { return super.quickLook(with: event) }
        let point = convert(event.locationInWindow, from: nil)
        let item = controller.item(at: point)
        let onName = BrowserForceClick.isForceClick(event) && controller.namePath(at: point) != nil
        if let item, !item.isDirectory, !onName, column.role != .open {
            controller.owner?.actions?.reveal(column.folder, item.path)
        }
        if !BrowserForceClick.quickLook(item, onName: onName, actions: controller.owner?.actions) {
            super.quickLook(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { controller?.owner?.actions?.copy() }
    @objc func paste(_ sender: Any?) { controller?.owner?.actions?.paste(false) }

    // Quick Look asks these on the main thread.
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { controller?.owner?.view?.quickLook.begin(panel) } }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { controller?.owner?.view?.quickLook.end(panel) } }
    }
}

extension ColumnTableView: NSSpringLoadingDestination {
    private func springFolder(_ info: any NSDraggingInfo) -> VaultPath? {
        guard let item = controller?.item(at: convert(info.draggingLocation, from: nil)), item.isDirectory else {
            return nil
        }
        return item.path
    }

    private func springOptions(_ info: any NSDraggingInfo) -> NSSpringLoadingOptions {
        guard let vaultID = controller?.owner?.view?.vaultID else { return .disabled }
        return BrowserSpringLoading.options(over: springFolder(info), info, vaultID: vaultID)
    }

    func springLoadingEntered(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springOptions(draggingInfo) }
    func springLoadingUpdated(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springOptions(draggingInfo) }
    func springLoadingHighlightChanged(_ draggingInfo: any NSDraggingInfo) {}

    func springLoadingActivated(_ activated: Bool, draggingInfo: any NSDraggingInfo) {
        guard activated, let folder = springFolder(draggingInfo) else { return }
        controller?.owner?.actions?.reveal(folder, nil)
    }
}

/// A column row: icon, name, and a chevron for folders.
final class ColumnCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("column")
    private let chevron = NSImageView()
    private let mark = ServerMarkView()

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        text.textColor = .labelColor
        text.drawsBackground = false
        text.isBordered = false
        text.focusRingType = .none
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        chevron.contentTintColor = .tertiaryLabelColor
        for subview in [icon, text, mark, chevron] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        imageView = icon
        textField = text
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: mark.leadingAnchor, constant: -2),
            mark.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -2),
            mark.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 8),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ item: FileItem, image: NSImage, updateName: Bool) {
        imageView?.image = image
        if updateName { textField?.stringValue = item.name }
        chevron.isHidden = !item.isDirectory
        mark.show(item.serverMark)
        alphaValue = item.entry.isHidden || item.name.hasPrefix(".") ? 0.6 : 1
        setAccessibilityLabel(item.accessibilityName)
    }
}

/// The preview column for a selected file: its render (the node's 512 px size) or icon, name, kind, size and date.
final class ColumnPreviewView: NSView {
    private weak var coordinator: FileColumnsView.Coordinator?
    private let picture = PassiveImageView()
    private let name = NSTextField(wrappingLabelWithString: "")
    private let details = NSTextField(wrappingLabelWithString: "")
    private var shown: FileItem?

    init(coordinator: FileColumnsView.Coordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 6
        picture.layer?.masksToBounds = true
        name.alignment = .center
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.maximumNumberOfLines = 3
        name.lineBreakMode = .byTruncatingMiddle
        details.alignment = .center
        details.font = .systemFont(ofSize: 11)
        details.textColor = .secondaryLabelColor
        for subview in [picture, name, details] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        // 256 pt square, narrower when the pane is.
        let preferred = picture.widthAnchor.constraint(equalToConstant: 256)
        preferred.priority = .defaultHigh
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            picture.centerXAnchor.constraint(equalTo: centerXAnchor),
            preferred,
            picture.heightAnchor.constraint(equalTo: picture.widthAnchor),
            picture.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            name.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 14),
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            details.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 6),
            details.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            details.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    func show(_ item: FileItem, image: (NSImage, Bool)) {
        shown = item
        picture.image = image.0
        picture.imageScaling = image.1 ? .scaleProportionallyUpOrDown : .scaleProportionallyDown
        name.stringValue = item.name
        var lines = [item.kind]
        if let size = item.size { lines.append(Format.bytes(size)) }
        if item.modified != nil { lines.append("Modified \(BrowserFormat.modified(item))") }
        if let mark = item.serverMark { lines.append(mark.label) }
        details.stringValue = lines.joined(separator: "\n")
        setAccessibilityLabel(item.accessibilityName)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let shown { coordinator?.actions?.open(shown) }
    }

    override func quickLook(with event: NSEvent) {
        if !BrowserForceClick.quickLook(shown, onName: false, actions: coordinator?.actions) { super.quickLook(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        coordinator?.actions?.menu(shown.map { [$0] } ?? [])
    }

    override func swipe(with event: NSEvent) {
        if !BrowserPages.swipe(event, actions: coordinator?.actions) { super.swipe(with: event) }
    }
}
