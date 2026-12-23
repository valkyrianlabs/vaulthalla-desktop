import AppKit
import Foundation
import QuickLookUI
import Synchronization
import VHNodes
import VHTransport

/// Space bar Quick Look over vault files. Each file goes the way ``QuickLookRoute`` says:
/// - a video plays in place in ``MediaPreviewPanel``, streamed from the node (the original over HTTP ranges, or the
///   node's H.264 transcode), when it is the only file selected;
/// - a RAW photo, a large image or a video among several files shows the node's large render (`/preview?size=2048`,
///   a JPEG of a few hundred KB) at once;
/// - a small file is downloaded whole (`/download/content`), as before, and Quick Look shows it natively (a copy
///   already here, RAW included, is reused);
/// - anything else, and every final failure, shows a card with the file's icon and the reason: never an endless
///   spinner.
///
/// A file that is only in the vault's buckets is downloaded by the server first, all of it. Space on that one file asks
/// for it: at once up to ``BucketFetch/askAbove``, after a question above. Moving on to such a file with the preview
/// open, or selecting it among others, only says where it is.
///
/// Copies and renders go into a private temporary folder (0700, one per app run), deleted when the browser closes and
/// when the app quits.
final class QuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let lanes: any FileLaneService
    private let policy = QuickLookRoute.Policy()
    private var vaultID: Int64?
    private var items: [FileItem] = []
    private var previews: [String: PreviewItem] = [:]
    private var downloads: [String: Task<Void, Never>] = [:]
    /// Originals downloaded this run, by content signature: Quick Look reuses them (and decodes RAW from them).
    private var originals: [String: URL] = [:]
    /// Files that are only in the buckets, by content signature: the ones the person opened, and the ones the server
    /// has got since.
    private var requested: Set<String> = []
    private var arrived: Set<String> = []
    /// Files whose preview is only the card saying where they are: made anew when the selection or the request changes.
    private var cards: Set<String> = []
    /// The server got a file from a bucket, so the vault's listings changed.
    var onServerHasFile: (Int64) -> Void = { _ in }
    private var player: MediaPreviewPanel?
    private var playback: MediaPlayback?
    private var posterTask: Task<Void, Never>?
    /// Forwards keys the panels don't handle (arrows, Space) to the browser, so the selection moves under them.
    weak var keyTarget: NSResponder? {
        didSet { player?.keyTarget = keyTarget }
    }

    init(lanes: any FileLaneService) {
        self.lanes = lanes
    }

    // MARK: Panel control

    var isVisible: Bool { isQuickLookVisible || player?.isVisible == true }

    private var isQuickLookVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    /// Space: shows the preview for `selected`, or closes it.
    func toggle(_ selected: [FileItem], vaultID: Int64) {
        if isVisible {
            if isQuickLookVisible { QLPreviewPanel.shared().orderOut(nil) }
            player?.close()
            return
        }
        self.vaultID = vaultID
        items = selected.filter { !$0.isDirectory }
        dropCards()
        if items.count == 1, isAway(items[0]), !request(items[0]) { return }
        present()
    }

    /// Whether the server would have to get the file from a bucket to show more than a card.
    private func isAway(_ item: FileItem) -> Bool {
        guard item.isInBucketsOnly else {
            // The listing knows by now. Freed again later, it is away again.
            arrived.remove(item.contentSignature)
            return false
        }
        guard !arrived.contains(item.contentSignature) else { return false }
        return switch route(for: item) {
        case .local, .unavailable: false
        case .download, .render, .stream: true
        }
    }

    /// The person opened a file that is only in the buckets: false when they decided against it.
    private func request(_ item: FileItem) -> Bool {
        let bytes = item.size ?? 0
        if BucketFetch.asks(bytes) {
            let alert = NSAlert()
            alert.messageText = BucketFetch.notThereTitle
            alert.informativeText = BucketFetch.openQuestion(bytes)
            alert.addButton(withTitle: BucketFetch.openAction)
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        requested.insert(item.contentSignature)
        dropCards()
        return true
    }

    private func dropCards() {
        for key in cards { previews[key] = nil }
        cards.removeAll()
    }

    private func hasArrived(_ item: FileItem, vaultID: Int64) {
        requested.remove(item.contentSignature)
        if arrived.insert(item.contentSignature).inserted { onServerHasFile(vaultID) }
    }

    /// The selection changed: the preview (if open) follows it, switching between the player and Quick Look when the
    /// kind of selection changes.
    func update(_ selected: [FileItem], vaultID: Int64) {
        self.vaultID = vaultID
        let files = selected.filter { !$0.isDirectory }
        guard files.map(\.contentSignature) != items.map(\.contentSignature) else { return }
        items = files
        dropCards()
        guard isVisible else { return }
        present()
    }

    private func present() {
        if let video = streamable(items) {
            if isQuickLookVisible { QLPreviewPanel.shared().orderOut(nil) }
            showPlayer(video)
            return
        }
        if player?.isVisible == true { player?.close() }
        if isQuickLookVisible {
            QLPreviewPanel.shared().reloadData()
        } else {
            QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
        }
    }

    /// The selection's one file when it plays in place.
    private func streamable(_ files: [FileItem]) -> FileItem? {
        guard files.count == 1, let file = files.first, case .stream = route(for: file) else { return nil }
        return file
    }

    private func route(for item: FileItem) -> QuickLookRoute {
        QuickLookRoute.route(for: item, hasLocalCopy: originals[item.contentSignature] != nil,
                             canPlayOriginal: MediaPlayback.canPlay(item), policy: policy)
    }

    /// The browser view calls these from its `QLPreviewPanelController` methods.
    func begin(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
    }

    func end(_ panel: QLPreviewPanel) {
        panel.dataSource = nil
        panel.delegate = nil
        for task in downloads.values { task.cancel() }
        downloads.removeAll()
    }

    // MARK: Playing in place

    /// A streaming playback of `item` for another view (the gallery's stage); nil when it doesn't stream.
    func playback(for item: FileItem, vaultID: Int64, convertsOnStart: Bool = true) -> MediaPlayback? {
        let made = MediaPlayback(item: item, vaultID: vaultID, lanes: lanes, convertsOnStart: convertsOnStart)
        made?.onServerHasFile = { [weak self] in self?.hasArrived(item, vaultID: vaultID) }
        return made
    }

    private func showPlayer(_ item: FileItem) {
        guard let vaultID else { return }
        if playback?.item.contentSignature != item.contentSignature {
            stopPlayback()
            guard let made = MediaPlayback(item: item, vaultID: vaultID, lanes: lanes,
                                           getsOnStart: requested.contains(item.contentSignature)) else { return }
            made.onServerHasFile = { [weak self] in
                self?.hasArrived(item, vaultID: vaultID)
                if item.hasThumbnail { self?.loadPoster(for: item, vaultID: vaultID) }
            }
            playback = made
        }
        guard let playback else { return }
        let panel = player ?? makePlayer()
        panel.show(playback, poster: nil, over: (keyTarget as? NSView)?.window)
        // The poster is a new render: of a file the server doesn't have, it would get the whole file for it.
        if item.hasThumbnail, playback.isOnServer { loadPoster(for: item, vaultID: vaultID) }
    }

    private func makePlayer() -> MediaPreviewPanel {
        let panel = MediaPreviewPanel()
        panel.keyTarget = keyTarget
        panel.onClose = { [weak self] in self?.stopPlayback() }
        player = panel
        return panel
    }

    private func loadPoster(for item: FileItem, vaultID: Int64) {
        posterTask?.cancel()
        posterTask = Task { [weak self, lanes] in
            guard let data = try? await Self.render(item, size: 1024, vaultID: vaultID, lanes: lanes),
                  let image = NSImage(data: data), !Task.isCancelled,
                  let self, playback?.item.contentSignature == item.contentSignature else { return }
            player?.stage.setPoster(image)
        }
    }

    private func stopPlayback() {
        posterTask?.cancel()
        posterTask = nil
        playback?.stop()
        playback = nil
        player?.stage.show(nil, poster: nil)
    }

    // MARK: Data source

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        items.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard items.indices.contains(index) else { return nil }
        return preview(for: items[index])
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown, let keyTarget else { return false }
        keyTarget.keyDown(with: event)
        return true
    }

    // MARK: Previews

    private func preview(for item: FileItem) -> PreviewItem {
        let key = item.contentSignature
        if let existing = previews[key] { return existing }
        let made = PreviewItem(title: item.name)
        previews[key] = made
        guard let vaultID else { return made }
        if isAway(item) {
            if requested.contains(key), items.count == 1 {
                startGetting(item, into: made, vaultID: vaultID)
            } else {
                showCard(item, items.count > 1 ? BucketFetch.selectOnlyThis : BucketFetch.previewNote(item.size ?? 0), in: made)
                cards.insert(key)
            }
            return made
        }
        fill(made, with: item, vaultID: vaultID)
        return made
    }

    private func fill(_ made: PreviewItem, with item: FileItem, vaultID: Int64) {
        switch route(for: item) {
        case .local:
            made.url = originals[item.contentSignature]
        case .download:
            startDownload(item, into: made, vaultID: vaultID)
        case .render(let size):
            startRender(item, size: size, into: made, vaultID: vaultID)
        case .stream:
            // Playing in place needs it on its own; among several files, its poster.
            if item.hasThumbnail {
                startRender(item, size: policy.renderSize, into: made, vaultID: vaultID)
            } else {
                showCard(item, "Select only this video and press Space to play it.", in: made)
            }
        case .unavailable(let reason):
            showCard(item, reason, in: made)
        }
    }

    /// Waits until the server has the file, saying so, then goes on as for any other.
    private func startGetting(_ item: FileItem, into made: PreviewItem, vaultID: Int64) {
        let key = item.contentSignature
        showCard(item, BucketFetch.waiting(item.size ?? 0), in: made)
        let lanes = lanes
        downloads[key] = Task { [weak self] in
            var failure: TransferError?
            do throws(TransferError) {
                try await lanes.waitUntilOnServer(vaultID: vaultID, path: item.path.rawValue)
            } catch {
                failure = error
            }
            guard let self else { return }
            downloads[key] = nil
            switch failure {
            case .cancelled:
                previews[key] = nil
                return
            // The account may look but not download: the server's preview answers for itself.
            case nil, .forbidden:
                hasArrived(item, vaultID: vaultID)
                fill(made, with: item, vaultID: vaultID)
            case let error?:
                requested.remove(key)
                showCard(item, error.message, in: made)
                previews[key] = nil
            }
            Self.refreshPanel()
        }
    }

    private func startDownload(_ item: FileItem, into made: PreviewItem, vaultID: Int64) {
        let key = item.contentSignature
        guard let target = Self.newCopyFolder() else {
            showCard(item, "There's no private temporary folder for previews on this Mac.", in: made)
            return
        }
        let destination = target.appending(path: item.name, directoryHint: .notDirectory)
        made.title = "\(item.name): downloading…"
        let lanes = lanes
        downloads[key] = Task { [weak self] in
            do throws(TransferError) {
                _ = try await lanes.download(vaultID: vaultID, path: item.path.rawValue, isDirectory: false,
                                             to: destination) { _, _ in }
                made.url = destination
                made.title = item.name
                self?.originals[key] = destination
            } catch {
                if case .cancelled = error {
                    self?.previews[key] = nil
                } else {
                    self?.showCard(item, error.message, in: made)
                    // Shown now; asked again next time.
                    self?.previews[key] = nil
                }
            }
            self?.downloads[key] = nil
            Self.refreshPanel()
        }
    }

    private func startRender(_ item: FileItem, size: Int, into made: PreviewItem, vaultID: Int64) {
        let key = item.contentSignature
        made.title = item.name
        let lanes = lanes
        downloads[key] = Task { [weak self] in
            do throws(TransferError) {
                let data = try await Self.render(item, size: size, vaultID: vaultID, lanes: lanes)
                guard let folder = Self.newCopyFolder() else { throw .disk("no private temporary folder") }
                let name = (item.name as NSString).deletingPathExtension + ".jpg"
                let file = folder.appending(path: name, directoryHint: .notDirectory)
                do {
                    try data.write(to: file, options: [.atomic])
                } catch {
                    throw .disk(error.localizedDescription)
                }
                made.url = file
            } catch {
                if case .cancelled = error {
                    self?.previews[key] = nil
                } else {
                    let reason = Self.renderFailure(error, item: item)
                    self?.showCard(item, reason, in: made)
                    if error.isPreviewPending { self?.previews[key] = nil }
                }
            }
            self?.downloads[key] = nil
            Self.refreshPanel()
        }
    }

    /// The node's render of `item`, waiting a little while it is still being made (202, busy).
    static func render(_ item: FileItem, size: Int, vaultID: Int64, lanes: any FileLaneService)
        async throws(TransferError) -> Data
    {
        let path = item.path.rawValue
        let schedule = PreviewPoll.Schedule(first: .milliseconds(500), cap: .seconds(5), limit: .seconds(60))
        return try await PreviewPoll.run(schedule, sleep: { try await Task.sleep(for: $0) }) {
            () throws(TransferError) -> PreviewPoll.Step<Data> in
            do throws(TransferError) {
                return .done(try await lanes.thumbnail(vaultID: vaultID, path: path, size: size))
            } catch {
                if error.isPreviewPending { return .wait(after: nil) }
                throw error
            }
        }
    }

    private static func renderFailure(_ error: TransferError, item: FileItem) -> String {
        let what = item.isVideo ? "a poster for this video" : item.isCameraRaw ? "a preview of this RAW photo"
            : "a preview of this file"
        switch error {
        case .status(415, _), .status(422, _), .notFound:
            return "This node can't make \(what). Download it to open it on this Mac."
        case .status(503, _), .busy:
            return "The node is busy. Try again in a moment."
        default:
            return error.message
        }
    }

    /// Shows the file's icon and `reason` in place of a preview (a PNG in the private folder).
    private func showCard(_ item: FileItem, _ reason: String, in made: PreviewItem) {
        made.title = item.name
        guard let folder = Self.newCopyFolder(), let png = PreviewCard.png(for: item, reason: reason) else {
            made.title = "\(item.name): \(reason)"
            return
        }
        let file = folder.appending(path: "\((item.name as NSString).deletingPathExtension).png",
                                    directoryHint: .notDirectory)
        if (try? png.write(to: file, options: [.atomic])) != nil { made.url = file }
    }

    private static func refreshPanel() {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().refreshCurrentPreviewItem()
        }
    }

    /// Deletes this browser's copies (the browser closed) and stops playback.
    func discardCopies() {
        player?.close()
        stopPlayback()
        for task in downloads.values { task.cancel() }
        downloads.removeAll()
        let urls = previews.values.compactMap(\.url) + Array(originals.values)
        previews.removeAll()
        originals.removeAll()
        requested.removeAll()
        arrived.removeAll()
        cards.removeAll()
        items.removeAll()
        for url in Set(urls) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    // MARK: Temporary folder

    private static let runFolder: URL = FileManager.default.temporaryDirectory
        .appending(path: "Vaulthalla Quick Look", directoryHint: .isDirectory)
        .appending(path: UUID().uuidString, directoryHint: .isDirectory)

    /// This run's private folder for copies: created 0700 inside a 0700 parent, nil if that can't be guaranteed.
    static func copiesFolder() -> URL? {
        let manager = FileManager.default
        let parent = runFolder.deletingLastPathComponent()
        do {
            for folder in [parent, runFolder] {
                if !manager.fileExists(atPath: folder.path(percentEncoded: false)) {
                    try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
                }
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path(percentEncoded: false))
            }
            return runFolder
        } catch {
            return nil
        }
    }

    /// One new 0700 folder per copy, so each keeps its own name (and extension) and names never collide.
    private static func newCopyFolder() -> URL? {
        guard let folder = copiesFolder() else { return nil }
        let target = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return target
        } catch {
            return nil
        }
    }

    /// Deletes this run's copies (the app quits).
    static func removeAllCopies() {
        try? FileManager.default.removeItem(at: runFolder)
    }
}

/// The picture Quick Look shows when there is no preview: the file's icon, its name and why.
enum PreviewCard {
    static func png(for item: FileItem, reason: String) -> Data? {
        let size = NSSize(width: 640, height: 420)
        let icon = FileIcons.icon(for: item)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.windowBackgroundColor.setFill()
            rect.fill()
            icon.draw(in: NSRect(x: (rect.width - 192) / 2, y: 170, width: 192, height: 192))
            let centered = NSMutableParagraphStyle()
            centered.alignment = .center
            let name = NSAttributedString(string: item.name, attributes: [
                .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: centered,
            ])
            name.draw(in: NSRect(x: 32, y: 120, width: rect.width - 64, height: 28))
            let words = NSAttributedString(string: reason, attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: centered,
            ])
            words.draw(in: NSRect(x: 48, y: 30, width: rect.width - 96, height: 84))
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
}

/// One file in the Quick Look panel: its local copy (or render, or card) once there, and a title saying what's
/// happening until then.
///
/// Quick Look reads `previewItemURL` and `previewItemTitle` from its own queues, not only the main thread: once the
/// copy exists, `-[QLPreviewView shouldUseAsyncLoading]` asks for the URL inside a file coordination block. A
/// main-actor getter traps there, so this class is nonisolated and keeps its state behind a lock.
nonisolated final class PreviewItem: NSObject, QLPreviewItem, Sendable {
    private struct State {
        var url: URL?
        var title: String
    }

    private let state: Mutex<State>

    init(title: String) {
        state = Mutex(State(url: nil, title: title))
    }

    var url: URL? {
        get { state.withLock { $0.url } }
        set { state.withLock { $0.url = newValue } }
    }

    var title: String {
        get { state.withLock { $0.title } }
        set { state.withLock { $0.title = newValue } }
    }

    var previewItemURL: URL! { url }
    var previewItemTitle: String! { title }
}
