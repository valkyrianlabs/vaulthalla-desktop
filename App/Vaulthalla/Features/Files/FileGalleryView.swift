import AppKit
import QuickLookUI
import SwiftUI
import VHNodes

/// Gallery view: the selected file large inside the window, the folder as a filmstrip under it, no popup. The stage
/// shows the node's large render through ``ThumbnailStore`` (never the original), asked for the shown file and its two
/// neighbours only (``FileGallery``); a file without a render shows its icon. Pinch and smart zoom magnify the stage,
/// a two-finger swipe across it moves one file, the arrow keys move along the strip. Same keys, menus, drags and drops
/// as the other views. The controls beside the name play the folder's pictures as a slideshow, in the window or in full
/// screen (``GallerySlideshow``).
struct FileGalleryView: NSViewRepresentable {
    var items: [FileItem]
    var generation: Int
    @Binding var selection: Set<String>
    @Binding var renameRequest: VaultPath?
    var folder: VaultPath
    var vaultID: Int64
    var actions: BrowserActions
    var quickLook: QuickLookController
    var thumbnails: ThumbnailStore
    var renders: ThumbnailStore
    /// Where the slideshow's interval is kept.
    var preferences: FileBrowserPreferences

    func makeCoordinator() -> Coordinator { Coordinator(preferences: preferences) }

    func makeNSView(context: Context) -> GalleryView {
        let gallery = GalleryView(coordinator: context.coordinator)
        context.coordinator.gallery = gallery
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.stripScrolled(_:)),
                                               name: NSView.boundsDidChangeNotification,
                                               object: gallery.stripScroll.contentView)
        context.coordinator.apply(self, force: true)
        return gallery
    }

    func updateNSView(_ gallery: GalleryView, context: Context) {
        context.coordinator.apply(self, force: false)
    }

    static func dismantleNSView(_ gallery: GalleryView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.view?.thumbnails.stop(ObjectIdentifier(coordinator))
        coordinator.view?.renders.stop(ObjectIdentifier(coordinator))
        coordinator.stopMedia()
        coordinator.slideshow.end()
        coordinator.view = nil
        coordinator.editor.cancel()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        weak var gallery: GalleryView?
        var view: FileGalleryView?
        private(set) var items: [FileItem] = []
        private var rows: [String: Int] = [:]
        private var generation = -1
        private var applying = false
        /// The file on the stage.
        private(set) var focus: Int?
        private var staged: String?
        /// The render size the stage asks for; grows with the window, never shrinks (the bigger render is kept).
        private var renderSize = 1024
        private var laidOut = false
        /// The focused video, playing in place on the stage (streamed; a conversion only when asked).
        private var playback: MediaPlayback?
        /// The folder's pictures as a slideshow: it moves the strip's selection like a person would.
        let slideshow: GallerySlideshow
        lazy var editor = BrowserRenameEditor(
            ended: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    guard let self, let view, let gallery else { return }
                    apply(view, force: false)
                    gallery.window?.makeFirstResponder(gallery.strip)
                }
            },
            commit: { [weak self] item, name in self?.actions?.commitRename(item, name) }
        )

        var actions: BrowserActions? { view?.actions }

        init(preferences: FileBrowserPreferences) {
            slideshow = GallerySlideshow(preferences: preferences)
            super.init()
            slideshow.select = { [weak self] id in self?.select(id) }
            slideshow.activityChanged = { [weak self] in self?.prefetch() }
            slideshow.restoreFocus = { [weak self] in
                guard let gallery = self?.gallery else { return }
                gallery.window?.makeFirstResponder(gallery.strip)
            }
            slideshow.wantsPixels = { [weak self] pixels in self?.stageResized(pixels: pixels) }
        }

        var focusedItem: FileItem? {
            guard let focus, items.indices.contains(focus) else { return nil }
            return items[focus]
        }

        var selectedItems: [FileItem] {
            guard let gallery else { return [] }
            return gallery.strip.selectionIndexPaths.sorted().compactMap {
                items.indices.contains($0.item) ? items[$0.item] : nil
            }
        }

        func apply(_ view: FileGalleryView, force: Bool) {
            self.view = view
            guard let gallery else { return }
            applying = true
            defer { applying = false }
            let reloaded = force || view.generation != generation && !editor.isEditing
            if reloaded {
                generation = view.generation
                items = view.items
                rows = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
                gallery.strip.reloadData()
                DispatchQueue.main.async { [weak self] in self?.reportVisibleStrip() }
            }
            // The stage always shows a file: a gallery opened with nothing (listed) selected selects the first.
            let ids = items.map(\.id)
            let entering = FileGallery.selection(entering: ids, selection: view.selection)
            if entering != view.selection {
                let selection = view.$selection
                DispatchQueue.main.async { selection.wrappedValue = entering }
            }
            let wanted = Set(entering.compactMap { rows[$0] }.map { IndexPath(item: $0, section: 0) })
            if gallery.strip.selectionIndexPaths != wanted { gallery.strip.selectionIndexPaths = wanted }
            let focus = FileGallery.focus(ids, selection: entering)
            if reloaded {
                let pictures = Set(items.lazy.filter(FileSlideshow.shows).map(\.id))
                slideshow.update(order: ids, isSlide: pictures.contains, shown: focus.map { ids[$0] })
            }
            refocus(focus, scroll: force)
            view.quickLook.keyTarget = gallery.strip
            view.thumbnails.onChange = { [weak self] keys in self?.thumbnailsArrived(keys) }
            view.renders.onChange = { [weak self] keys in self?.rendersArrived(keys) }
            startRequestedRename()
        }

        private func refocus(_ index: Int?, scroll: Bool) {
            guard let gallery else { return }
            let moved = index != focus
            focus = index
            if (moved || scroll), let index {
                let path = IndexPath(item: index, section: 0)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = scroll ? 0 : 0.2
                    gallery.strip.animator().scrollToItems(at: [path], scrollPosition: .centeredHorizontally)
                }
            }
            showStage()
            slideshow.stageMoved(focusedItem?.id)
        }

        /// The stage size changed: a bigger window asks for the bigger render.
        func stageResized(pixels: Double) {
            let size = FileGallery.renderSize(stagePixels: pixels)
            let first = !laidOut
            laidOut = true
            guard first || size > renderSize else { return }
            renderSize = max(renderSize, size)
            if first { refocus(focus, scroll: true) } else { showStage(refresh: true) }
            prefetch()
        }

        /// Puts the focused file on the stage when it changed, or again (`refresh`) when a better image arrived.
        private func showStage(refresh: Bool = false) {
            guard let gallery else { return }
            guard let item = focusedItem else {
                staged = nil
                stageMedia(nil)
                gallery.show(nil, image: nil, isPicture: false, updateName: true)
                slideshow.display(nil, image: nil, isPicture: false)
                return
            }
            if item.contentSignature != staged {
                staged = item.contentSignature
                gallery.stage.resetZoom()
                prefetch()
            } else if !refresh {
                return
            }
            let (image, isPicture) = stageImage(for: item)
            gallery.show(item, image: image, isPicture: isPicture, updateName: !editor.isEditing(gallery.nameField))
            slideshow.display(item, image: image, isPicture: isPicture)
            stageMedia(item, poster: isPicture ? image : nil)
        }

        /// A video on the stage plays in place over its poster; anything else stops it.
        private func stageMedia(_ item: FileItem?, poster: NSImage? = nil) {
            guard let gallery, let view else { return }
            if let playback, playback.item.contentSignature == item?.contentSignature {
                gallery.media.setPoster(poster)
                return
            }
            stopMedia()
            if let item {
                playback = view.quickLook.playback(for: item, vaultID: view.vaultID, convertsOnStart: false)
            }
            gallery.media.show(playback, poster: poster)
            gallery.media.isHidden = playback == nil
        }

        func stopMedia() {
            playback?.stop()
            playback = nil
            gallery?.media.show(nil, poster: nil)
            gallery?.media.isHidden = true
        }

        /// The render if it's here; a smaller one, then the strip's thumbnail, stand in while it comes; else the icon.
        private func stageImage(for item: FileItem) -> (NSImage, Bool) {
            guard let view, item.hasThumbnail else { return (GalleryView.bigIcon(for: item), false) }
            for size in [renderSize, 1024, FileColumnsView.previewSize] where size <= renderSize {
                if let render = view.renders.image(for: item, vaultID: view.vaultID, size: size) { return (render, true) }
            }
            if let thumbnail = view.thumbnails.image(for: item, vaultID: view.vaultID, size: FileGridView.thumbnailSize,
                                                     reusingSize: FileListView.thumbnailSize) {
                return (thumbnail, true)
            }
            return (GalleryView.bigIcon(for: item), false)
        }

        /// Asks for the shown file's render and its neighbours', nothing further: the strip's neighbours, or while the
        /// slideshow plays (or is in full screen) the pictures before and after in its own order.
        private func prefetch() {
            guard laidOut, let view, let focus else { return }
            let wanted = slideshow.isActive
                ? slideshow.state.neighbours.compactMap { rows[$0].map { items[$0] } }
                : FileGallery.prefetch(around: focus, count: items.count).map { items[$0] }
            view.renders.want(wanted, vaultID: view.vaultID, size: renderSize, owner: ObjectIdentifier(self))
        }

        private func rendersArrived(_ keys: Set<String>) {
            guard let view, let item = focusedItem else { return }
            if keys.contains(ThumbnailStore.key(item, vaultID: view.vaultID, size: renderSize)) { showStage(refresh: true) }
        }

        private func thumbnailsArrived(_ keys: Set<String>) {
            guard let gallery, let view else { return }
            for path in gallery.strip.indexPathsForVisibleItems() where items.indices.contains(path.item) {
                let item = items[path.item]
                guard keys.contains(ThumbnailStore.key(item, vaultID: view.vaultID, size: FileListView.thumbnailSize)),
                      let cell = gallery.strip.item(at: path) as? FilmstripItem else { continue }
                configure(cell, with: item)
            }
            if let item = focusedItem,
               keys.contains(ThumbnailStore.key(item, vaultID: view.vaultID, size: FileListView.thumbnailSize)) {
                showStage(refresh: true)
            }
        }

        @objc func stripScrolled(_ notification: Notification) { reportVisibleStrip() }

        private func reportVisibleStrip() {
            guard let gallery, let view else { return }
            let visible = gallery.strip.indexPathsForVisibleItems().compactMap {
                items.indices.contains($0.item) ? items[$0.item] : nil
            }
            view.thumbnails.want(visible, vaultID: view.vaultID, size: FileListView.thumbnailSize,
                                 reusingSize: FileGridView.thumbnailSize, owner: ObjectIdentifier(self))
        }

        // MARK: Moving

        /// ← and →, and a two-finger swipe across the stage: one file along the strip.
        func step(_ delta: Int) {
            guard let gallery, let focus else { return }
            let next = FileGallery.step(from: focus, by: delta, count: items.count)
            guard next != focus else { return }
            gallery.strip.selectionIndexPaths = [IndexPath(item: next, section: 0)]
            selectionChanged()
        }

        /// The slideshow's move: `id` selected in the strip, as a click would.
        private func select(_ id: String) {
            guard let gallery, let row = rows[id] else { return }
            gallery.strip.selectionIndexPaths = [IndexPath(item: row, section: 0)]
            selectionChanged()
        }

        private func selectionChanged() {
            guard !applying, let view else { return }
            let selected = selectedItems
            view.selection = Set(selected.map(\.id))
            view.quickLook.update(selected, vaultID: view.vaultID)
            refocus(FileGallery.focus(items.map(\.id), selection: view.selection), scroll: false)
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            selectionChanged()
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            selectionChanged()
        }

        // MARK: Rename

        func startRequestedRename() {
            guard gallery?.window != nil, let request = view?.renameRequest, request == focusedItem?.path else { return }
            DispatchQueue.main.async { [weak self] in self?.beginRename(request) }
        }

        private func beginRename(_ request: VaultPath) {
            guard let gallery, let view, view.renameRequest == request, let item = focusedItem, item.path == request,
                  editor.start(item: item, field: gallery.nameField) else { return }
            if view.renameRequest == request { view.renameRequest = nil }
        }

        /// The shown file's path when `point` (gallery coordinates) is on its name under the stage.
        func namePath(at point: NSPoint) -> VaultPath? {
            guard let gallery, let item = focusedItem, !editor.isEditing(gallery.nameField) else { return nil }
            let field = gallery.nameField
            let hit = field.convert(point, from: gallery)
            guard field.bounds.contains(hit) else { return nil }
            return item.path
        }

        // MARK: Strip data

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            items.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath)
            -> NSCollectionViewItem
        {
            let cell = collectionView.makeItem(withIdentifier: FilmstripItem.identifier, for: indexPath)
            if let cell = cell as? FilmstripItem, items.indices.contains(indexPath.item) {
                configure(cell, with: items[indexPath.item])
            }
            return cell
        }

        private func configure(_ cell: FilmstripItem, with item: FileItem) {
            guard let view else { return }
            let thumbnail = item.hasThumbnail
                ? view.thumbnails.image(for: item, vaultID: view.vaultID, size: FileListView.thumbnailSize,
                                        reusingSize: FileGridView.thumbnailSize) : nil
            cell.show(item, thumbnail: thumbnail)
            cell.onDoubleClick = { [weak self] in self?.actions?.open(item) }
        }

        /// The strip item under `point` (strip coordinates).
        func stripItem(at point: NSPoint) -> FileItem? {
            guard let index = gallery?.strip.indexPathForItem(at: point), items.indices.contains(index.item) else {
                return nil
            }
            return items[index.item]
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
            let index = proposedIndexPath.pointee.item
            if dropOperation.pointee != .on || !items.indices.contains(index) || !items[index].isDirectory {
                proposedIndexPath.pointee = NSIndexPath(forItem: items.count, inSection: 0)
                dropOperation.pointee = .before
            }
            return operation(for: info, onto: dropTarget(index: index, operation: dropOperation.pointee))
        }

        func collectionView(_ collectionView: NSCollectionView, acceptDrop info: any NSDraggingInfo,
                            indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
            accept(info, onto: dropTarget(index: indexPath.item, operation: dropOperation))
        }

        private func dropTarget(index: Int, operation: NSCollectionView.DropOperation) -> VaultPath? {
            guard let view else { return nil }
            return operation == .on && items.indices.contains(index) && items[index].isDirectory
                ? items[index].path : view.folder
        }

        /// What dropping on `target` (nil: the open folder) does.
        func operation(for info: any NSDraggingInfo, onto target: VaultPath?) -> NSDragOperation {
            guard let view else { return [] }
            let target = target ?? view.folder
            if let paths = BrowserDrop.entries(info.draggingPasteboard, vaultID: view.vaultID) {
                return BrowserDrop.operation(moving: paths, into: target, copy: BrowserDrop.isCopyModifierDown)
            }
            return BrowserDrop.fileURLs(info.draggingPasteboard).isEmpty ? [] : .copy
        }

        func accept(_ info: any NSDraggingInfo, onto target: VaultPath?) -> Bool {
            guard let view else { return false }
            let target = target ?? view.folder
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

        func typeSelect(_ characters: String) {
            let now = Date.now
            typed = now.timeIntervalSince(typedAt) > 1 ? characters : typed + characters
            typedAt = now
            guard let index = items.firstIndex(where: {
                $0.name.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
            }), let gallery else { return }
            gallery.strip.selectionIndexPaths = [IndexPath(item: index, section: 0)]
            selectionChanged()
        }
    }
}

// MARK: - Views

/// The gallery's AppKit side: the stage (a magnifiable scroll view), the name under it, the filmstrip at the bottom.
final class GalleryView: NSView {
    let stage = GalleryStageView()
    let picture = PassiveImageView()
    /// A video's player, over the stage while a video is focused.
    let media = MediaStageView(controls: .floating)
    let nameField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    /// Play or pause, the interval and full screen, at the right of the name.
    let slideshowControls = SlideshowControls(style: .inline)
    let strip = FilmstripView()
    let stripScroll = BrowserScrollView()
    weak var coordinator: FileGalleryView.Coordinator?

    /// The icon a file without a render shows on the stage.
    static func bigIcon(for item: FileItem) -> NSImage {
        // A copy: the cached icon is shared with every list row and tile.
        let icon = (FileIcons.icon(for: item).copy() as? NSImage) ?? FileIcons.icon(for: item)
        icon.size = NSSize(width: 256, height: 256)
        return icon
    }

    init(coordinator: FileGalleryView.Coordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
        build()
    }

    required init?(coder: NSCoder) { nil }

    private func build() {
        let canvas = GalleryCanvas()
        canvas.gallery = self
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.imageAlignment = .alignCenter
        picture.autoresizingMask = [.width, .height]
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 4
        picture.layer?.masksToBounds = true
        picture.setAccessibilityRole(.image)
        canvas.addSubview(picture)
        stage.documentView = canvas
        stage.gallery = self
        stage.pages = { [weak self] in self?.coordinator?.actions }
        stage.onStep = { [weak self] delta in self?.coordinator?.step(delta) }

        nameField.alignment = .center
        nameField.font = .systemFont(ofSize: 13, weight: .medium)
        nameField.textColor = .labelColor
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.maximumNumberOfLines = 1
        detailField.alignment = .center
        detailField.font = .systemFont(ofSize: 11)
        detailField.textColor = .secondaryLabelColor
        detailField.lineBreakMode = .byTruncatingTail

        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = NSSize(width: 64, height: 64)
        layout.minimumInteritemSpacing = 6
        layout.minimumLineSpacing = 6
        layout.sectionInset = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        strip.collectionViewLayout = layout
        strip.gallery = self
        strip.isSelectable = true
        strip.allowsMultipleSelection = true
        strip.allowsEmptySelection = false
        strip.backgroundColors = [.clear]
        strip.register(FilmstripItem.self, forItemWithIdentifier: FilmstripItem.identifier)
        strip.dataSource = coordinator
        strip.delegate = coordinator
        strip.registerForDraggedTypes([.vaulthallaEntry, .fileURL])
        strip.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        strip.setDraggingSourceOperationMask(.copy, forLocal: false)
        strip.setAccessibilityLabel("Files")
        stripScroll.documentView = strip
        stripScroll.hasHorizontalScroller = true
        stripScroll.hasVerticalScroller = false
        stripScroll.verticalScrollElasticity = .none
        stripScroll.autohidesScrollers = true
        stripScroll.drawsBackground = false
        stripScroll.contentView.postsBoundsChangedNotifications = true
        // Two fingers scroll the strip; three-finger swipes still go back and forward.
        stripScroll.pages = { [weak self] in self?.coordinator?.actions }
        stripScroll.fluidPageSwipes = false

        slideshowControls.actions = coordinator?.slideshow.inlineActions
        coordinator?.slideshow.inlineControls = slideshowControls

        let separator = NSBox()
        separator.boxType = .separator
        media.isHidden = true
        for subview in [stage, media, nameField, detailField, slideshowControls, separator, stripScroll] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            stage.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stage.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stage.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            media.topAnchor.constraint(equalTo: stage.topAnchor),
            media.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            media.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            media.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            nameField.topAnchor.constraint(equalTo: stage.bottomAnchor, constant: 10),
            nameField.centerXAnchor.constraint(equalTo: centerXAnchor),
            nameField.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            detailField.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 2),
            detailField.centerXAnchor.constraint(equalTo: centerXAnchor),
            detailField.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            // Centred names stop short of the controls on the right (and so as far from the left edge).
            nameField.trailingAnchor.constraint(lessThanOrEqualTo: slideshowControls.leadingAnchor, constant: -8),
            detailField.trailingAnchor.constraint(lessThanOrEqualTo: slideshowControls.leadingAnchor, constant: -8),
            slideshowControls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            slideshowControls.centerYAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 1),
            separator.topAnchor.constraint(equalTo: detailField.bottomAnchor, constant: 10),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            stripScroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            stripScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            stripScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stripScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stripScroll.heightAnchor.constraint(equalToConstant: 86),
        ])
        registerForDraggedTypes([.vaulthallaEntry, .fileURL])
        addGestureRecognizer(BrowserRenameGesture(
            nameAt: { [weak self] point in self?.coordinator?.namePath(at: point) },
            isSelected: { [weak self] path in self?.coordinator?.selectedItems.map(\.path) == [path] },
            request: { [weak self] path in self?.coordinator?.view?.renameRequest = path }
        ))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Keys go to the strip, as they would to the list or the grid.
        BrowserFocus.claim(strip)
        coordinator?.slideshow.galleryWindow = window
        coordinator?.startRequestedRename()
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        let size = stage.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        coordinator?.stageResized(pixels: Double(max(size.width, size.height) * scale))
    }

    /// Shows `item` on the stage: its render (`isPicture`) filling the stage, or its icon at icon size.
    func show(_ item: FileItem?, image: NSImage?, isPicture: Bool, updateName: Bool) {
        picture.image = image
        picture.imageScaling = isPicture ? .scaleProportionallyUpOrDown : .scaleProportionallyDown
        picture.layer?.cornerRadius = isPicture ? 4 : 0
        picture.setAccessibilityLabel(item?.accessibilityName)
        if updateName { nameField.stringValue = item?.name ?? "" }
        nameField.toolTip = item?.name
        detailField.stringValue = item.map(Self.detail) ?? ""
    }

    private static func detail(_ item: FileItem) -> String {
        var parts = [item.kind]
        if let size = item.size { parts.append(Format.bytes(size)) }
        if item.modified != nil { parts.append(BrowserFormat.modified(item)) }
        if let mark = item.serverMark { parts.append(mark.label) }
        return parts.joined(separator: " · ")
    }

    override func swipe(with event: NSEvent) {
        if !BrowserPages.swipe(event, actions: coordinator?.actions) { super.swipe(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        coordinator?.actions?.menu(coordinator?.selectedItems ?? [])
    }

    // Drops on the stage and around it land in the open folder.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        coordinator?.operation(for: sender, onto: nil) ?? []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        coordinator?.operation(for: sender, onto: nil) ?? []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        coordinator?.accept(sender, onto: nil) ?? false
    }
}

/// The stage: magnifiable by pinch and smart zoom, panned with two fingers once zoomed in. At fit size a sideways
/// two-finger swipe moves one file (``GallerySwipe``); three-finger swipes go back and forward through folders.
final class GalleryStageView: NSScrollView {
    weak var gallery: GalleryView?
    var pages: (() -> BrowserActions?)?
    var onStep: (Int) -> Void = { _ in }
    private var swipeStep = GallerySwipe()
    static let zoomLimit: CGFloat = 6

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = Self.zoomLimit
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        drawsBackground = false
        scrollerStyle = .overlay
    }

    required init?(coder: NSCoder) { nil }

    private var isZoomed: Bool { magnification > minMagnification + 0.001 }

    override func tile() {
        super.tile()
        // The canvas is the visible area at fit size; magnification scales it from there.
        if let canvas = documentView, canvas.frame.size != contentSize { canvas.setFrameSize(contentSize) }
    }

    func resetZoom() {
        if isZoomed { magnification = minMagnification }
    }

    override func scrollWheel(with event: NSEvent) {
        if isZoomed { return super.scrollWheel(with: event) }
        if event.hasPreciseScrollingDeltas {
            // Momentum after the fingers lift moves nothing more.
            guard event.momentumPhase.isEmpty else { return }
            if event.phase.contains(.began) { swipeStep.began() }
            let step = swipeStep.changed(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY))
            if step != 0 { onStep(step) }
        } else {
            // A mouse wheel: one file per click.
            let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
            if delta != 0 { onStep(delta < 0 ? 1 : -1) }
        }
    }

    override func magnify(with event: NSEvent) {
        let before = magnification
        super.magnify(with: event)
        let limits = [minMagnification, maxMagnification]
        if limits.contains(where: { abs(magnification - $0) < 0.001 }), abs(before - magnification) > 0.001 {
            BrowserHaptics.snap()
        }
    }

    /// Smart zoom (a two-finger double tap, when the person has it on): in at the point, or back to fit.
    override func smartMagnify(with event: NSEvent) {
        guard let canvas = documentView else { return super.smartMagnify(with: event) }
        let point = canvas.convert(event.locationInWindow, from: nil)
        let target: CGFloat = isZoomed ? minMagnification : 2.5
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            animator().setMagnification(target, centeredAt: point)
        }
    }

    override func swipe(with event: NSEvent) {
        if !BrowserPages.swipe(event, actions: pages?()) { super.swipe(with: event) }
    }
}

/// The stage's picture: clicks, force clicks and menus go to the canvas under it.
final class PassiveImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The stage's document view: clicks give keys back to the strip, a double click opens, force click is Quick Look.
final class GalleryCanvas: NSView {
    weak var gallery: GalleryView?

    override func mouseDown(with event: NSEvent) {
        guard let gallery else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(gallery.strip)
        if event.clickCount == 2, let item = gallery.coordinator?.focusedItem { gallery.coordinator?.actions?.open(item) }
    }

    override func quickLook(with event: NSEvent) {
        if !BrowserForceClick.quickLook(gallery?.coordinator?.focusedItem, onName: false,
                                        actions: gallery?.coordinator?.actions) {
            super.quickLook(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        gallery?.coordinator?.actions?.menu(gallery?.coordinator?.selectedItems ?? [])
    }
}

/// The filmstrip: holds the keys while the gallery shows (← → move, Space, Return and the rest as in the grid).
final class FilmstripView: NSCollectionView {
    weak var gallery: GalleryView?
    private var coordinator: FileGalleryView.Coordinator? { gallery?.coordinator }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let slideshow = coordinator?.slideshow, handleSlideshowKey(event, flags: flags, slideshow) { return }
        if flags.isEmpty, event.keyCode == 123 || event.keyCode == 124 {
            coordinator?.step(event.keyCode == 123 ? -1 : 1)
            return
        }
        if BrowserKeys.handle(event, actions: coordinator?.actions, selected: { coordinator?.selectedItems ?? [] }) {
            return
        }
        let typing = event.modifierFlags.intersection([.command, .control, .option])
        if typing.isEmpty, let characters = event.characters, !characters.isEmpty,
           characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) {
            coordinator?.typeSelect(characters)
            return
        }
        super.keyDown(with: event)
    }

    /// ⌥⌘Y plays the slideshow in full screen (Quick Look's shortcut). While it plays in the window, Space and Escape
    /// pause it and ← → move between pictures (pausing too); paused, the keys are the gallery's again.
    private func handleSlideshowKey(_ event: NSEvent, flags: NSEvent.ModifierFlags, _ slideshow: GallerySlideshow)
        -> Bool
    {
        if flags == [.command, .option], event.charactersIgnoringModifiers?.lowercased() == "y" {
            slideshow.toggleFullScreen()
            return true
        }
        guard slideshow.state.isPlaying, flags.isEmpty else { return false }
        switch event.keyCode {
        case 49, 53: slideshow.pause()
        case 123: slideshow.step(-1)
        case 124: slideshow.step(1)
        default: return false
        }
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if let path = indexPathForItem(at: point), !selectionIndexPaths.contains(path) {
            selectionIndexPaths = [path]
            delegate?.collectionView?(self, didSelectItemsAt: [path])
        }
        return coordinator?.actions?.menu(coordinator?.selectedItems ?? [])
    }

    /// Force click (or the person's Look Up gesture) on a strip tile: Quick Look for it.
    override func quickLook(with event: NSEvent) {
        let item = coordinator?.stripItem(at: convert(event.locationInWindow, from: nil))
        if !BrowserForceClick.quickLook(item, onName: false, actions: coordinator?.actions) {
            super.quickLook(with: event)
        }
    }

    override func swipe(with event: NSEvent) {
        if !BrowserPages.swipe(event, actions: coordinator?.actions) { super.swipe(with: event) }
    }

    @objc func copy(_ sender: Any?) { coordinator?.actions?.copy() }
    @objc func paste(_ sender: Any?) { coordinator?.actions?.paste(false) }

    // Quick Look asks these on the main thread.
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { coordinator?.view?.quickLook.begin(panel) } }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { coordinator?.view?.quickLook.end(panel) } }
    }
}

extension FilmstripView: NSSpringLoadingDestination {
    private func springFolder(_ info: any NSDraggingInfo) -> VaultPath? {
        guard let item = coordinator?.stripItem(at: convert(info.draggingLocation, from: nil)), item.isDirectory else {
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

/// One strip tile: the thumbnail (or icon), outlined when selected.
final class FilmstripItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("FilmstripItem")

    private let picture = NSImageView()
    private let mark = ServerMarkView(size: 12)
    var onDoubleClick: () -> Void = {}

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 7
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 4
        picture.layer?.masksToBounds = true
        picture.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(picture)
        view.addSubview(mark)
        NSLayoutConstraint.activate([
            mark.topAnchor.constraint(equalTo: view.topAnchor, constant: 1),
            mark.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -1),
            picture.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            picture.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            picture.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            picture.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
        ])
    }

    func show(_ item: FileItem, thumbnail: NSImage?) {
        picture.image = thumbnail ?? FileIcons.icon(for: item)
        picture.imageScaling = thumbnail == nil ? .scaleProportionallyUpOrDown : .scaleProportionallyDown
        view.alphaValue = item.entry.isHidden || item.name.hasPrefix(".") ? 0.6 : 1
        mark.show(item.serverMark)
        view.toolTip = item.accessibilityName
        view.setAccessibilityLabel(item.accessibilityName)
        updateHighlight()
    }

    override var isSelected: Bool {
        didSet { updateHighlight() }
    }

    private func updateHighlight() {
        view.layer?.backgroundColor = isSelected
            ? NSColor(srgbRed: 0.13, green: 0.83, blue: 0.93, alpha: 0.16).cgColor : NSColor.clear.cgColor
        view.layer?.borderWidth = isSelected ? 1.5 : 0
        view.layer?.borderColor = NSColor(srgbRed: 0.13, green: 0.83, blue: 0.93, alpha: 0.7).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2 { onDoubleClick() }
    }
}
