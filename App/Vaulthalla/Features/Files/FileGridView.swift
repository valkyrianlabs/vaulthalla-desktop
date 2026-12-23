import AppKit
import QuickLookUI
import SwiftUI
import VHNodes

/// The icon grid: an NSCollectionView with thumbnails for files whose plan has one (``ThumbnailStore``, asked only for
/// the items on screen) and Finder icons for the rest. Same keys, drags and drops as the list. Pinching resizes the
/// icons (``FileIconSize``); the size is kept with the view choice.
struct FileGridView: NSViewRepresentable {
    var items: [FileItem]
    var generation: Int
    @Binding var selection: Set<String>
    @Binding var renameRequest: VaultPath?
    var folder: VaultPath
    var vaultID: Int64
    var actions: BrowserActions
    var quickLook: QuickLookController
    var thumbnails: ThumbnailStore
    var iconSize: Double
    var setIconSize: (Double) -> Void

    /// Thumbnail pixels on the long side at the standard icon size (2x on Retina); the list reuses these.
    static let thumbnailSize = 256

    /// A tile for icons `size` points tall: the picture 1.19 times as wide, the name's two lines under it.
    static func itemSize(for size: Double) -> NSSize {
        NSSize(width: (size * 1.19).rounded() + 24, height: size + 54)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = Self.itemSize(for: iconSize)
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 10
        layout.sectionInset = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)

        let grid = BrowserCollectionView()
        let coordinator = context.coordinator
        grid.coordinator = coordinator
        grid.addGestureRecognizer(BrowserRenameGesture(
            nameAt: { [weak coordinator] point in coordinator?.namePath(at: point) },
            isSelected: { [weak coordinator] path in coordinator?.selectedItems.map(\.path) == [path] },
            request: { [weak coordinator] path in coordinator?.view?.renameRequest = path }
        ))
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.register(FileGridItem.self, forItemWithIdentifier: FileGridItem.identifier)
        grid.dataSource = context.coordinator
        grid.delegate = context.coordinator
        grid.registerForDraggedTypes([.vaulthallaEntry, .fileURL])
        grid.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.setAccessibilityLabel("Files")

        let scroll = BrowserScrollView()
        scroll.pages = { [weak coordinator] in coordinator?.actions }
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.scrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        context.coordinator.grid = grid
        context.coordinator.apply(self, force: true)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.apply(self, force: false)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.view?.thumbnails.stop(ObjectIdentifier(coordinator))
        coordinator.view = nil
        coordinator.editor.cancel()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        weak var grid: BrowserCollectionView?
        var view: FileGridView?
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
        /// The size while a pinch runs (and until the saved size catches up), else the saved one.
        private var pinchSize: Double?
        private var pinching = false
        private var shownIconSize = 0.0
        private(set) var thumbnailSize = FileGridView.thumbnailSize

        var actions: BrowserActions? { view?.actions }
        var iconSize: Double { pinchSize ?? view?.iconSize ?? FileIconSize.standard }

        func apply(_ view: FileGridView, force: Bool) {
            self.view = view
            guard let grid else { return }
            applying = true
            defer { applying = false }
            if !pinching, let pinchSize, abs(pinchSize - view.iconSize) < 0.01 { self.pinchSize = nil }
            applyIconSize()
            if force || view.generation != generation && !editor.isEditing {
                generation = view.generation
                items = view.items
                rows = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
                grid.reloadData()
                DispatchQueue.main.async { [weak self] in self?.reportVisible() }
            }
            let wanted = Set(view.selection.compactMap { rows[$0] }.map { IndexPath(item: $0, section: 0) })
            if grid.selectionIndexPaths != wanted {
                grid.selectionIndexPaths = wanted
                if let first = wanted.min() { grid.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge) }
            }
            view.quickLook.keyTarget = grid
            view.thumbnails.onChange = { [weak self] keys in self?.refresh(keys) }
            startRequestedRename()
        }

        var selectedItems: [FileItem] {
            guard let grid else { return [] }
            return grid.selectionIndexPaths.sorted().compactMap { items.indices.contains($0.item) ? items[$0.item] : nil }
        }

        /// The item under `point` (grid coordinates), if any.
        func item(at point: NSPoint) -> FileItem? {
            guard let index = grid?.indexPathForItem(at: point), items.indices.contains(index.item) else { return nil }
            return items[index.item]
        }

        // MARK: Pinch

        /// A pinch on the grid: the icons follow it live, the trackpad taps at the standard size and the ends, and
        /// the size is saved when the fingers lift.
        func pinch(_ event: NSEvent) {
            if event.phase.contains(.began) { pinching = true }
            let old = iconSize
            let new = FileIconSize.pinched(old, by: event.magnification)
            if FileIconSize.reachesDetent(from: old, to: new) { BrowserHaptics.snap() }
            pinchSize = new
            applyIconSize()
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) || event.phase.isEmpty {
                pinching = false
                view?.setIconSize(new)
            }
        }

        private func applyIconSize() {
            guard let grid, let layout = grid.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
            let size = iconSize
            guard size != shownIconSize else { return }
            shownIconSize = size
            layout.itemSize = FileGridView.itemSize(for: size)
            layout.invalidateLayout()
            for case let cell as FileGridItem in grid.visibleItems() { cell.setIconSize(size) }
            let pixels = FileIconSize.thumbnailPixels(for: size)
            guard pixels != thumbnailSize else { return }
            thumbnailSize = pixels
            DispatchQueue.main.async { [weak self] in self?.reportVisible() }
        }

        func startRequestedRename() {
            guard grid?.window != nil, let request = view?.renameRequest, rows[request.rawValue] != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.beginRename(request) }
        }

        func namePath(at point: NSPoint) -> VaultPath? {
            guard let grid, let index = grid.indexPathForItem(at: point), items.indices.contains(index.item),
                  let cell = grid.item(at: index) as? FileGridItem, !editor.isEditing(cell.nameField),
                  cell.nameField.bounds.contains(cell.nameField.convert(point, from: grid)) else { return nil }
            return items[index.item].path
        }

        private func beginRename(_ request: VaultPath) {
            guard let grid, let view, view.renameRequest == request, let row = rows[request.rawValue] else { return }
            let index = IndexPath(item: row, section: 0)
            grid.selectionIndexPaths = [index]
            selectionChanged()
            grid.scrollToItems(at: [index], scrollPosition: .nearestVerticalEdge)
            grid.layoutSubtreeIfNeeded()
            guard let cell = grid.item(at: index) as? FileGridItem,
                  editor.start(item: items[row], field: cell.nameField) else { return }
            if view.renameRequest == request { view.renameRequest = nil }
        }

        // MARK: Data

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            items.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath)
            -> NSCollectionViewItem
        {
            let cell = collectionView.makeItem(withIdentifier: FileGridItem.identifier, for: indexPath)
            if let cell = cell as? FileGridItem, items.indices.contains(indexPath.item) {
                configure(cell, with: items[indexPath.item])
            }
            return cell
        }

        private func configure(_ cell: FileGridItem, with item: FileItem) {
            guard let view else { return }
            let thumbnail = item.hasThumbnail
                ? view.thumbnails.image(for: item, vaultID: view.vaultID, size: thumbnailSize,
                                        reusingSize: FileGridView.thumbnailSize) : nil
            cell.setIconSize(iconSize)
            cell.show(item, thumbnail: thumbnail, updateName: !editor.isEditing(cell.nameField))
            cell.onDoubleClick = { [weak self] in self?.actions?.open(item) }
        }

        @objc func scrolled(_ notification: Notification) {
            reportVisible()
        }

        private func reportVisible() {
            guard let grid, let view else { return }
            let visible = grid.indexPathsForVisibleItems().compactMap {
                items.indices.contains($0.item) ? items[$0.item] : nil
            }
            view.actions.visible(visible)
            // Large icons ask for the 512 px thumbnail even where the 256 one stands in meanwhile.
            view.thumbnails.want(visible, vaultID: view.vaultID, size: thumbnailSize, owner: ObjectIdentifier(self))
        }

        /// Redraws the visible cells whose thumbnail arrived.
        private func refresh(_ keys: Set<String>) {
            guard let grid, let view else { return }
            for path in grid.indexPathsForVisibleItems() where items.indices.contains(path.item) {
                let item = items[path.item]
                let key = ThumbnailStore.key(item, vaultID: view.vaultID, size: thumbnailSize)
                guard keys.contains(key), let cell = grid.item(at: path) as? FileGridItem else { continue }
                configure(cell, with: item)
            }
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            selectionChanged()
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            selectionChanged()
        }

        private func selectionChanged() {
            guard !applying, let view else { return }
            let selected = selectedItems
            view.selection = Set(selected.map(\.id))
            view.quickLook.update(selected, vaultID: view.vaultID)
        }

        // MARK: Drag out

        func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>,
                            with event: NSEvent) -> Bool { true }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath)
            -> (any NSPasteboardWriting)?
        {
            guard items.indices.contains(indexPath.item), let view else { return nil }
            return EntryPromiseProvider(item: items[indexPath.item], vaultID: view.vaultID,
                                        download: view.actions.promiseDownload)
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
            BrowserDragKeeper.keep([collectionView, self], for: session)
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
            BrowserDragKeeper.release(session)
        }

        // MARK: Drop in

        func collectionView(_ collectionView: NSCollectionView, validateDrop info: any NSDraggingInfo,
                            proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            guard let view else { return [] }
            let index = proposedIndexPath.pointee.item
            var target = view.folder
            if dropOperation.pointee == .on, items.indices.contains(index), items[index].isDirectory {
                target = items[index].path
            } else {
                // Anywhere else: the open folder (the whole grid highlights).
                proposedIndexPath.pointee = NSIndexPath(forItem: items.count, inSection: 0)
                dropOperation.pointee = .before
            }
            if let paths = BrowserDrop.entries(info.draggingPasteboard, vaultID: view.vaultID) {
                return BrowserDrop.operation(moving: paths, into: target, copy: BrowserDrop.isCopyModifierDown)
            }
            return BrowserDrop.fileURLs(info.draggingPasteboard).isEmpty ? [] : .copy
        }

        func collectionView(_ collectionView: NSCollectionView, acceptDrop info: any NSDraggingInfo,
                            indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
            guard let view else { return false }
            let target = dropOperation == .on && items.indices.contains(indexPath.item) && items[indexPath.item].isDirectory
                ? items[indexPath.item].path : view.folder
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

        // MARK: Type-to-select

        private var typed = ""
        private var typedAt = Date.distantPast

        /// Selects the first item whose name starts with what was typed in the last second.
        func typeSelect(_ characters: String) {
            let now = Date.now
            typed = now.timeIntervalSince(typedAt) > 1 ? characters : typed + characters
            typedAt = now
            guard let index = items.firstIndex(where: {
                $0.name.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
            }), let grid else { return }
            let path = IndexPath(item: index, section: 0)
            grid.selectionIndexPaths = [path]
            grid.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
            selectionChanged()
        }
    }
}

/// The grid's collection view: Finder's keys, type-to-select, the context menu and Quick Look panel control.
final class BrowserCollectionView: NSCollectionView {
    weak var coordinator: FileGridView.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        coordinator?.startRequestedRename()
        BrowserFocus.claim(self)
    }

    override func keyDown(with event: NSEvent) {
        if BrowserKeys.handle(event, actions: coordinator?.actions, selected: { coordinator?.selectedItems ?? [] }) {
            return
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        if flags.isEmpty, let characters = event.characters, !characters.isEmpty,
           characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) {
            coordinator?.typeSelect(characters)
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if let path = indexPathForItem(at: point) {
            if !selectionIndexPaths.contains(path) {
                selectionIndexPaths = [path]
                delegate?.collectionView?(self, didSelectItemsAt: [path])
            }
            return coordinator?.actions?.menu(coordinator?.selectedItems ?? [])
        }
        selectionIndexPaths = []
        delegate?.collectionView?(self, didDeselectItemsAt: [])
        return coordinator?.actions?.menu([])
    }

    @objc func copy(_ sender: Any?) { coordinator?.actions?.copy() }
    @objc func paste(_ sender: Any?) { coordinator?.actions?.paste(false) }

    /// Pinch: bigger or smaller icons (only sent when the person has "Zoom in or out" on).
    override func magnify(with event: NSEvent) {
        guard let coordinator else { return super.magnify(with: event) }
        coordinator.pinch(event)
    }

    /// Force click (or the person's Look Up gesture) on a tile: Quick Look; on the name it renames instead.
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

extension BrowserCollectionView: NSSpringLoadingDestination {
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

/// One tile: the thumbnail (or icon) above the name, highlighted when selected.
final class FileGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("FileGridItem")

    private let picture = NSImageView()
    let nameField = NSTextField(wrappingLabelWithString: "")
    private let highlight = NSView()
    private let mark = ServerMarkView()
    private var pictureWidth: NSLayoutConstraint?
    private var pictureHeight: NSLayoutConstraint?
    var onDoubleClick: () -> Void = {}

    override func loadView() {
        view = NSView()
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 10
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 6
        picture.layer?.masksToBounds = true
        nameField.alignment = .center
        nameField.maximumNumberOfLines = 2
        nameField.lineBreakMode = .byWordWrapping
        nameField.cell?.truncatesLastVisibleLine = true
        nameField.font = .systemFont(ofSize: 12)
        nameField.textColor = .labelColor
        for subview in [highlight, picture, nameField] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        view.addSubview(mark)
        let width = picture.widthAnchor.constraint(equalToConstant: 100)
        let height = picture.heightAnchor.constraint(equalToConstant: 84)
        pictureWidth = width
        pictureHeight = height
        NSLayoutConstraint.activate([
            highlight.topAnchor.constraint(equalTo: view.topAnchor),
            highlight.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            highlight.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            highlight.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            picture.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            picture.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            width,
            height,
            mark.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            mark.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
            nameField.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 6),
            nameField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            nameField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
        ])
    }

    /// The picture box for icons `size` points tall (``FileGridView/itemSize(for:)``).
    func setIconSize(_ size: Double) {
        if pictureWidth == nil { _ = view }
        let width = CGFloat((size * 1.19).rounded())
        let height = CGFloat(size)
        guard pictureWidth?.constant != width || pictureHeight?.constant != height else { return }
        pictureWidth?.constant = width
        pictureHeight?.constant = height
        picture.layer?.cornerRadius = max(4, height / 14)
    }

    func show(_ item: FileItem, thumbnail: NSImage?, updateName: Bool) {
        picture.image = thumbnail ?? FileIcons.icon(for: item)
        picture.imageScaling = thumbnail == nil ? .scaleProportionallyUpOrDown : .scaleProportionallyDown
        if updateName { nameField.stringValue = item.name }
        nameField.toolTip = item.name
        mark.show(item.serverMark)
        view.alphaValue = item.entry.isHidden || item.name.hasPrefix(".") ? 0.6 : 1
        view.setAccessibilityLabel(item.accessibilityName)
        updateHighlight()
    }

    override var isSelected: Bool {
        didSet { updateHighlight() }
    }

    private func updateHighlight() {
        highlight.layer?.backgroundColor = isSelected
            ? NSColor(srgbRed: 0.13, green: 0.83, blue: 0.93, alpha: 0.16).cgColor : NSColor.clear.cgColor
        highlight.layer?.borderWidth = isSelected ? 1 : 0
        highlight.layer?.borderColor = NSColor(srgbRed: 0.13, green: 0.83, blue: 0.93, alpha: 0.45).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2 { onDoubleClick() }
    }
}
