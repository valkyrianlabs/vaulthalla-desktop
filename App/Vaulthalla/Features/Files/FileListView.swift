import AppKit
import QuickLookUI
import SwiftUI
import VHNodes

/// The list: an NSTableView (Name, Date Modified, Size, Kind) with sortable columns, multiple selection, native
/// type-to-select, in-place rename on Return, drags to Finder as file promises, drops from Finder as uploads and
/// drops onto folders as moves. Only visible rows exist, so a folder of 10k+ entries scrolls smoothly.
struct FileListView: NSViewRepresentable {
    var items: [FileItem]
    var generation: Int
    @Binding var selection: Set<String>
    @Binding var sort: FileSort
    @Binding var renameRequest: VaultPath?
    var folder: VaultPath
    var vaultID: Int64
    var actions: BrowserActions
    var quickLook: QuickLookController
    var thumbnails: ThumbnailStore

    /// The smallest standard node thumbnail size covers the 18-point image at Retina resolution.
    static let thumbnailSize = 128

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = BrowserTableView()
        let coordinator = context.coordinator
        table.coordinator = coordinator
        table.addGestureRecognizer(BrowserRenameGesture(
            nameAt: { [weak coordinator] point in coordinator?.namePath(at: point) },
            isSelected: { [weak coordinator] path in coordinator?.selectedItems.map(\.path) == [path] },
            request: { [weak coordinator] path in coordinator?.view?.renameRequest = path }
        ))
        table.style = .inset
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsTypeSelect = true
        table.allowsColumnReordering = true
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 2)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel("Files")

        for column in Coordinator.Column.allCases {
            let made = NSTableColumn(identifier: column.identifier)
            made.title = column.title
            made.minWidth = column.minWidth
            made.width = column.width
            made.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: column.ascendsFirst)
            if column == .size { made.headerCell.alignment = .right }
            table.addTableColumn(made)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.registerForDraggedTypes([.vaulthallaEntry, .fileURL])
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.draggingDestinationFeedbackStyle = .regular

        let scroll = BrowserScrollView()
        scroll.pages = { [weak coordinator] in coordinator?.actions }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.viewportChanged(_:)),
                                                   name: name, object: scroll.contentView)
        }
        context.coordinator.table = table
        context.coordinator.apply(self, force: true)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.apply(self, force: false)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator, name: nil, object: scroll.contentView)
        coordinator.view?.thumbnails.stop(ObjectIdentifier(coordinator))
        coordinator.view = nil
        coordinator.editor.cancel()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        enum Column: String, CaseIterable {
            case name, modified, size, kind

            var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
            var title: String {
                switch self {
                case .name: "Name"
                case .modified: "Date Modified"
                case .size: "Size"
                case .kind: "Kind"
                }
            }
            var width: CGFloat {
                switch self {
                case .name: 320
                case .modified: 180
                case .size: 90
                case .kind: 150
                }
            }
            var minWidth: CGFloat { self == .name ? 160 : 70 }
            /// Finder starts dates and sizes newest/largest first.
            var ascendsFirst: Bool { self == .name || self == .kind }
            var sortKey: FileSort.Key {
                switch self {
                case .name: .name
                case .modified: .modified
                case .size: .size
                case .kind: .kind
                }
            }
        }

        weak var table: BrowserTableView?
        var view: FileListView?
        private(set) var items: [FileItem] = []
        private var rows: [String: Int] = [:]
        private var generation = -1
        private var applying = false
        lazy var editor = BrowserRenameEditor(
            ended: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    guard let self, let view else { return }
                    apply(view, force: false)
                }
            },
            commit: { [weak self] item, name in self?.actions?.commitRename(item, name) }
        )
        var actions: BrowserActions? { view?.actions }

        func apply(_ view: FileListView, force: Bool) {
            self.view = view
            guard let table else { return }
            applying = true
            defer { applying = false }
            let descriptor = NSSortDescriptor(key: Self.column(for: view.sort.key).rawValue, ascending: view.sort.ascending)
            if table.sortDescriptors.first != descriptor { table.sortDescriptors = [descriptor] }
            if force || view.generation != generation && !editor.isEditing {
                generation = view.generation
                items = view.items
                rows = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
                table.reloadData()
                DispatchQueue.main.async { [weak self] in self?.reportVisible() }
            }
            let wanted = IndexSet(view.selection.compactMap { rows[$0] })
            if table.selectedRowIndexes != wanted {
                table.selectRowIndexes(wanted, byExtendingSelection: false)
                if let first = wanted.first { table.scrollRowToVisible(first) }
            }
            view.quickLook.keyTarget = table
            view.thumbnails.onChange = { [weak self] keys in self?.refreshThumbnails(keys) }
            startRequestedRename()
        }

        @objc func viewportChanged(_ notification: Notification) { reportVisible() }

        func reportVisible() {
            guard let table, table.window != nil, let view else { return }
            let visible = visibleFileRows(table.rows(in: table.visibleRect), count: items.count)
            view.thumbnails.want(items[visible], vaultID: view.vaultID, size: FileListView.thumbnailSize,
                                 reusingSize: FileGridView.thumbnailSize, owner: ObjectIdentifier(self))
        }

        private func refreshThumbnails(_ keys: Set<String>) {
            guard let table, let view else { return }
            let nameColumn = table.column(withIdentifier: Column.name.identifier)
            guard nameColumn >= 0 else { return }
            for row in visibleFileRows(table.rows(in: table.visibleRect), count: items.count) {
                let item = items[row]
                let listKey = ThumbnailStore.key(item, vaultID: view.vaultID, size: FileListView.thumbnailSize)
                let gridKey = ThumbnailStore.key(item, vaultID: view.vaultID, size: FileGridView.thumbnailSize)
                guard keys.contains(listKey) || keys.contains(gridKey),
                      let cell = table.view(atColumn: nameColumn, row: row, makeIfNecessary: false) as? FileCellView else {
                    continue
                }
                cell.imageView?.image = fileImage(for: item)
                cell.mark?.show(item.serverMark)
            }
        }

        private func fileImage(for item: FileItem) -> NSImage {
            if item.hasThumbnail, let view,
               let image = view.thumbnails.image(for: item, vaultID: view.vaultID, size: FileListView.thumbnailSize,
                                                 reusingSize: FileGridView.thumbnailSize) {
                return image
            }
            return FileIcons.icon(for: item)
        }

        func startRequestedRename() {
            guard table?.window != nil, let request = view?.renameRequest, rows[request.rawValue] != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.beginRename(request) }
        }

        static func column(for key: FileSort.Key) -> Column {
            switch key {
            case .name: .name
            case .modified: .modified
            case .size: .size
            case .kind: .kind
            }
        }

        var selectedItems: [FileItem] {
            guard let table else { return [] }
            return table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0] : nil }
        }

        // MARK: Data

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue),
                  items.indices.contains(row) else { return nil }
            let item = items[row]
            let cell = (tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? FileCellView)
                ?? FileCellView(column: column, identifier: tableColumn.identifier)
            switch column {
            case .name:
                cell.textField?.stringValue = item.name
                cell.imageView?.image = fileImage(for: item)
                cell.mark?.show(item.serverMark)
                cell.alphaValue = item.entry.isHidden || item.name.hasPrefix(".") ? 0.6 : 1
            case .modified: cell.textField?.stringValue = BrowserFormat.modified(item)
            case .size: cell.textField?.stringValue = BrowserFormat.size(item)
            case .kind: cell.textField?.stringValue = item.kind
            }
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            guard tableColumn?.identifier == Column.name.identifier, items.indices.contains(row) else { return nil }
            return items[row].name
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applying, let first = tableView.sortDescriptors.first, let key = first.key,
                  let column = Column(rawValue: key) else { return }
            view?.sort.key = column.sortKey
            view?.sort.ascending = first.ascending
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let view else { return }
            let selected = selectedItems
            view.selection = Set(selected.map(\.id))
            view.quickLook.update(selected, vaultID: view.vaultID)
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard items.indices.contains(row) else { return }
            actions?.open(items[row])
        }

        // MARK: Rename in place

        func namePath(at point: NSPoint) -> VaultPath? {
            guard let table else { return nil }
            let row = table.row(at: point)
            let column = table.column(withIdentifier: Column.name.identifier)
            guard items.indices.contains(row), column >= 0,
                  let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? FileCellView,
                  let field = cell.textField, !editor.isEditing(field) else { return nil }
            let hit = field.convert(point, from: table)
            guard field.bounds.contains(hit), hit.x <= field.intrinsicContentSize.width else { return nil }
            return items[row].path
        }

        private func beginRename(_ request: VaultPath) {
            guard let table, let view, view.renameRequest == request, let row = rows[request.rawValue] else { return }
            let column = table.column(withIdentifier: Column.name.identifier)
            guard column >= 0 else { return }
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
            table.layoutSubtreeIfNeeded()
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? FileCellView,
                  let field = cell.textField, editor.start(item: items[row], field: field) else { return }
            if view.renameRequest == request { view.renameRequest = nil }
        }

        // MARK: Drag out

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard items.indices.contains(row), let view else { return nil }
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

        /// The item under `point` (table coordinates), if any.
        func item(at point: NSPoint) -> FileItem? {
            guard let table else { return nil }
            let row = table.row(at: point)
            return items.indices.contains(row) ? items[row] : nil
        }

        // MARK: Drop in

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard let view else { return [] }
            var target = view.folder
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
            guard let view else { return false }
            let target = dropOperation == .on && items.indices.contains(row) && items[row].isDirectory
                ? items[row].path : view.folder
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
}

/// The list's table: Finder's keys, the context menu, and Quick Look panel control.
final class BrowserTableView: NSTableView {
    weak var coordinator: FileListView.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        coordinator?.startRequestedRename()
        coordinator?.reportVisible()
        BrowserFocus.claim(self)
    }

    override func keyDown(with event: NSEvent) {
        if BrowserKeys.handle(event, actions: coordinator?.actions, selected: { coordinator?.selectedItems ?? [] }) {
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, !selectedRowIndexes.contains(row) {
            selectRowIndexes([row], byExtendingSelection: false)
        } else if row < 0 {
            deselectAll(nil)
        }
        return coordinator?.actions?.menu(row < 0 ? [] : coordinator?.selectedItems ?? [])
    }

    @objc func copy(_ sender: Any?) { coordinator?.actions?.copy() }
    @objc func paste(_ sender: Any?) { coordinator?.actions?.paste(false) }

    /// Force click (or the person's Look Up gesture) on a row: Quick Look; on the name it renames instead.
    override func quickLook(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let onName = BrowserForceClick.isForceClick(event) && coordinator?.namePath(at: point) != nil
        if !BrowserForceClick.quickLook(coordinator?.item(at: point), onName: onName,
                                        actions: coordinator?.actions) {
            super.quickLook(with: event)
        }
    }

    // Quick Look asks these on the main thread.
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { coordinator?.view?.quickLook.begin(panel) } }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { coordinator?.view?.quickLook.end(panel) } }
    }
}

extension BrowserTableView: NSSpringLoadingDestination {
    private func springFolder(_ info: any NSDraggingInfo) -> VaultPath? {
        guard let item = coordinator?.item(at: convert(info.draggingLocation, from: nil)), item.isDirectory else {
            return nil
        }
        return item.path
    }

    private func springOptions(_ info: any NSDraggingInfo) -> NSSpringLoadingOptions {
        guard let vaultID = coordinator?.view?.vaultID else { return .disabled }
        return BrowserSpringLoading.options(over: springFolder(info), info, vaultID: vaultID)
    }

    func springLoadingEntered(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springOptions(draggingInfo) }
    func springLoadingUpdated(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springOptions(draggingInfo) }
    func springLoadingHighlightChanged(_ draggingInfo: any NSDraggingInfo) {}

    func springLoadingActivated(_ activated: Bool, draggingInfo: any NSDraggingInfo) {
        guard activated, let folder = springFolder(draggingInfo) else { return }
        coordinator?.actions?.reveal(folder, nil)
    }
}

/// A list cell: an icon and the name, or one secondary text.
final class FileCellView: NSTableCellView {
    /// The name column's: where the server has the file.
    private(set) var mark: ServerMarkView?

    init(column: FileListView.Coordinator.Column, identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        text.translatesAutoresizingMaskIntoConstraints = false
        text.drawsBackground = false
        text.isBordered = false
        text.isEditable = false
        text.focusRingType = .none
        addSubview(text)
        textField = text
        switch column {
        case .name:
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyUpOrDown
            addSubview(icon)
            imageView = icon
            let mark = ServerMarkView()
            addSubview(mark)
            self.mark = mark
            text.textColor = .labelColor
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 18),
                text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                text.trailingAnchor.constraint(equalTo: mark.leadingAnchor),
                mark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                mark.centerYAnchor.constraint(equalTo: centerYAnchor),
                text.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        default:
            text.textColor = .secondaryLabelColor
            text.lineBreakMode = .byTruncatingTail
            if column == .size {
                text.alignment = .right
                text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            }
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                text.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }

    required init?(coder: NSCoder) { nil }
}
