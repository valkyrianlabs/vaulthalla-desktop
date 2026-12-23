import AVFoundation
import AppKit
import UniformTypeIdentifiers
import VHNodes
import VHTransport

/// One video playing in place (Quick Look's player panel, the gallery's stage), streamed from the node: the original
/// over HTTP ranges when AVFoundation plays its type, the node's H.264 transcode otherwise, or when the original turns
/// out not to play (a codec this Mac lacks). Never a whole-file copy. Never autoplays, as in the web console; only one
/// playback plays at a time.
final class MediaPlayback {
    enum State: Equatable {
        /// Waiting for the node (the transcode is being made); the words say what is happening.
        case preparing(String)
        case ready
        /// Only the node's transcode can play it, and nobody asked for it yet (the gallery: browsing past a video
        /// doesn't start a conversion on the node). ``convert()`` starts it.
        case needsConversion
        /// The file is only in the vault's buckets, and nobody asked the server to get it yet: streaming its first
        /// second makes the server download all of it. ``getFromBucket()`` starts that.
        case needsFile(String)
        /// Final: the reason, shown with the poster or the file's icon.
        case failed(String)
    }

    let item: FileItem
    let player = AVPlayer()
    private(set) var state: State = .preparing("Loading…") {
        didSet { if state != oldValue { onChange(state) } }
    }
    var onChange: (State) -> Void = { _ in }
    /// The server has the file now (it was only in a bucket before): listings and posters may be asked for again.
    var onServerHasFile: () -> Void = {}
    /// Whether the transcode is what's playing (the stage says so).
    private(set) var playingTranscode = false

    private let vaultID: Int64
    private let lanes: any FileLaneService
    private let original: Bool
    private let transcode: String?
    private let convertsOnStart: Bool
    private let getsOnStart: Bool
    private(set) var isOnServer: Bool
    private var loader: MediaStreamLoader?
    private var preparing: Task<Void, Never>?
    private var playerObservation: NSKeyValueObservation?
    private var itemObservation: NSKeyValueObservation?
    /// The playback playing last: another one starting pauses it.
    private static weak var active: MediaPlayback?

    /// Whether this Mac plays the original's type (asked before streaming; a refusal at playback still falls back).
    static func canPlay(_ item: FileItem) -> Bool {
        if let mime = item.mimeType, AVURLAsset.isPlayableExtendedMIMEType(mime) { return true }
        let ext = (item.name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        return AVURLAsset.audiovisualContentTypes.contains(type)
    }

    /// A playback when `item` streams (``QuickLookRoute/stream(original:transcode:)``); nil otherwise.
    /// `convertsOnStart`: ask the node for its transcode as soon as one is needed (Space, an explicit request), or
    /// wait for ``convert()`` (the gallery). `getsOnStart`: have the server get the file from a bucket at once when it
    /// has to (the person opened it), or wait for ``getFromBucket()``.
    init?(item: FileItem, vaultID: Int64, lanes: any FileLaneService, convertsOnStart: Bool = true,
          getsOnStart: Bool = false) {
        guard case .stream(let original, let transcode) = QuickLookRoute.route(
            for: item, hasLocalCopy: false, canPlayOriginal: Self.canPlay(item)) else { return nil }
        self.item = item
        self.vaultID = vaultID
        self.lanes = lanes
        self.original = original
        self.transcode = transcode
        self.convertsOnStart = convertsOnStart
        self.getsOnStart = getsOnStart
        isOnServer = !item.isInBucketsOnly
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = true
        playerObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            guard player.timeControlStatus == .playing else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let other = Self.active, other !== self { other.player.pause() }
                Self.active = self
            }
        }
    }

    func start() {
        guard preparing == nil, player.currentItem == nil else { return }
        guard isOnServer else {
            if getsOnStart { getFromBucket() } else { state = .needsFile(BucketFetch.openQuestion(item.size ?? 0)) }
            return
        }
        if original { play(.original) } else { needTranscode() }
    }

    /// Has the server get the file from a bucket, then plays it (the stage's Get It and Play button).
    func getFromBucket() {
        guard !isOnServer, preparing == nil else { return }
        state = .preparing(BucketFetch.waiting(item.size ?? 0))
        let lanes = lanes, vaultID = vaultID, path = item.path.rawValue
        preparing = Task { [weak self] in
            do throws(TransferError) {
                try await lanes.waitUntilOnServer(vaultID: vaultID, path: path)
                guard let self, !Task.isCancelled else { return }
                preparing = nil
                isOnServer = true
                onServerHasFile()
                start()
            } catch {
                guard let self else { return }
                preparing = nil
                if case .cancelled = error { return }
                state = .failed(error.message)
            }
        }
    }

    /// Asks the node for the playable version (the stage's Convert button).
    func convert() {
        guard case .needsConversion = state, let transcode else { return }
        prepare(transcode)
    }

    private func needTranscode() {
        guard let transcode else { return }
        if convertsOnStart { prepare(transcode) } else { state = .needsConversion }
    }

    /// Stops playback and every request it has in flight.
    func stop() {
        preparing?.cancel()
        preparing = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loader?.cancelAll()
        loader = nil
        itemObservation = nil
    }

    private func play(_ source: VaultLanes.MediaSource) {
        loader?.cancelAll()
        let lanes = lanes, vaultID = vaultID, path = item.path.rawValue
        let isTranscode = source != .original
        let made = MediaStreamLoader(
            name: isTranscode ? (item.name as NSString).deletingPathExtension + ".mp4" : item.name,
            contentType: isTranscode ? UTType.mpeg4Movie.identifier
                : MediaStreamLoader.contentType(name: item.name, mimeType: item.mimeType)
        ) { range throws(TransferError) in
            try await lanes.mediaRange(vaultID: vaultID, path: path, source: source, range: range)
        }
        loader = made
        playingTranscode = isTranscode
        let asset = AVURLAsset(url: made.url)
        asset.resourceLoader.setDelegate(made, queue: made.queue)
        let playerItem = AVPlayerItem(asset: asset)
        itemObservation = playerItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let status = observed.status
            DispatchQueue.main.async { [weak self] in self?.itemStatus(status, source: source) }
        }
        state = .preparing(isTranscode ? "Loading the playable version…" : "Loading…")
        player.replaceCurrentItem(with: playerItem)
    }

    private func itemStatus(_ status: AVPlayerItem.Status, source: VaultLanes.MediaSource) {
        // A status that arrives after stop() or a switch of source is about an item that is gone.
        guard player.currentItem != nil, playingTranscode == (source != .original) else { return }
        switch status {
        case .readyToPlay:
            state = .ready
        case .failed:
            // A lane failure is the connection or the node: say so. Otherwise the codec: the transcode, once.
            if let laneError = loader?.lastError {
                state = .failed(laneError.message)
            } else if source == .original, transcode != nil {
                player.replaceCurrentItem(with: nil)
                needTranscode()
            } else {
                state = .failed(source == .original
                    ? "This Mac can't play this video, and the node offers no playable version. Download it to play it."
                    : "The playable version couldn't be played either. Download the file to play it in another player.")
            }
        default:
            break
        }
    }

    /// Waits for the node's transcode (asking is what starts it), then streams it.
    private func prepare(_ kind: String) {
        player.replaceCurrentItem(with: nil)
        loader?.cancelAll()
        state = .preparing("Preparing a playable version on the node…")
        let lanes = lanes, vaultID = vaultID, path = item.path.rawValue
        preparing = Task { [weak self] in
            do throws(TransferError) {
                try await PreviewPoll.run(
                    sleep: { try await Task.sleep(for: $0) },
                    waited: { elapsed in
                        let seconds = Int(elapsed.components.seconds)
                        guard seconds >= 5 else { return }
                        self?.state = .preparing("Preparing a playable version on the node… \(seconds) s\nLong videos take a while.")
                    }
                ) { () throws(TransferError) -> PreviewPoll.Step<Void> in
                    let answer = try await lanes.derivedState(vaultID: vaultID, path: path, kind: kind)
                    if let failure = answer.failure { throw failure }
                    return answer == .ready ? .done(()) : .wait(after: answer.retryAfter)
                }
                guard let self, !Task.isCancelled else { return }
                preparing = nil
                play(.derived(kind))
            } catch {
                guard let self else { return }
                preparing = nil
                if case .cancelled = error { return }
                state = .failed(error.message)
            }
        }
    }
}
