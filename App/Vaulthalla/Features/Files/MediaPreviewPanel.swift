import AVKit
import AppKit
import VHNodes

/// A streaming video on screen: the player, with the node's poster (or the file's icon) and what is happening over it
/// until the first frame can show, and the reason in place of the player when it can't play. Used by Quick Look's
/// player panel and the gallery's stage. The spinner only turns while ``MediaPlayback`` waits, which always ends
/// (ready, a final answer, or the poll's limit).
final class MediaStageView: NSView {
    let playerView = KeylessPlayerView()
    private let poster = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private static let convertTitle = "Convert for Playback"
    /// Converts, or has the server get the file: whichever ``MediaPlayback/State`` waits for.
    private let convert = NSButton(title: MediaStageView.convertTitle, target: nil, action: nil)
    private(set) var playback: MediaPlayback?
    private var posterImage: NSImage?
    private var icon: NSImage?

    init(controls: AVPlayerViewControlsStyle) {
        super.init(frame: .zero)
        wantsLayer = true
        playerView.controlsStyle = controls
        playerView.showsFullScreenToggleButton = true
        playerView.videoGravity = .resizeAspect
        poster.imageScaling = .scaleProportionallyUpOrDown
        poster.setAccessibilityRole(.image)
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 12)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        convert.bezelStyle = .push
        convert.target = self
        convert.action = #selector(convertTapped)
        convert.isHidden = true
        for subview in [playerView, poster, message, spinner, convert] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: topAnchor),
            playerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            playerView.bottomAnchor.constraint(equalTo: bottomAnchor),
            poster.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            poster.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            poster.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            poster.bottomAnchor.constraint(equalTo: message.topAnchor, constant: -8),
            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            message.bottomAnchor.constraint(equalTo: spinner.topAnchor, constant: -6),
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            convert.centerXAnchor.constraint(equalTo: centerXAnchor),
            convert.centerYAnchor.constraint(equalTo: spinner.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// Shows `playback` (started here; the owner stops it). `poster`: the node's render while it loads.
    func show(_ playback: MediaPlayback?, poster image: NSImage?) {
        if self.playback !== playback {
            self.playback?.onChange = { _ in }
            self.playback = playback
            playerView.player = playback?.player
            icon = playback.map { GalleryView.bigIcon(for: $0.item) }
            playback?.onChange = { [weak self] _ in self?.render() }
            playback?.start()
        }
        posterImage = image
        render()
    }

    /// The node's poster arrived (or a bigger one).
    func setPoster(_ image: NSImage?) {
        guard let image else { return }
        posterImage = image
        render()
    }

    @objc private func convertTapped() {
        if case .needsFile = playback?.state { playback?.getFromBucket() } else { playback?.convert() }
    }

    private func render() {
        convert.isHidden = true
        guard let playback else {
            playerView.isHidden = true
            poster.isHidden = true
            message.isHidden = true
            spinner.stopAnimation(nil)
            return
        }
        switch playback.state {
        case .ready:
            playerView.isHidden = false
            poster.isHidden = true
            message.isHidden = !playback.playingTranscode
            message.stringValue = "Playing a version converted on the node."
            spinner.stopAnimation(nil)
        case .preparing(let words):
            // The player stays underneath (its item is loading); the poster covers it until it can show a frame.
            playerView.isHidden = false
            poster.isHidden = false
            poster.image = posterImage ?? icon
            message.isHidden = false
            message.stringValue = words
            spinner.startAnimation(nil)
        case .needsConversion:
            playerView.isHidden = true
            poster.isHidden = false
            poster.image = posterImage ?? icon
            message.isHidden = false
            message.stringValue = "This Mac can't play this video's format. The node can convert it for playback."
            spinner.stopAnimation(nil)
            convert.title = Self.convertTitle
            convert.isHidden = false
        case .needsFile(let words):
            playerView.isHidden = true
            poster.isHidden = false
            poster.image = posterImage ?? icon
            message.isHidden = false
            message.stringValue = "\(BucketFetch.notThereTitle). \(words)"
            spinner.stopAnimation(nil)
            convert.title = BucketFetch.playAction
            convert.isHidden = false
        case .failed(let reason):
            playerView.isHidden = true
            poster.isHidden = false
            poster.image = posterImage ?? icon
            message.isHidden = false
            message.stringValue = reason
            spinner.stopAnimation(nil)
        }
    }
}

/// The player never takes the keys: Space, the arrows and the rest stay with the browser, as under Quick Look.
final class KeylessPlayerView: AVPlayerView {
    override var acceptsFirstResponder: Bool { false }
}

/// Quick Look for one video: a floating panel playing it in place, opened and closed with Space like Quick Look's own.
/// Keys typed while it is in front go to the browser (Space closes it, arrows move the selection and the panel
/// follows), and it only becomes key when a control needs it.
final class MediaPreviewPanel: NSPanel, NSWindowDelegate {
    let stage = MediaStageView(controls: .inline)
    /// Where Space, the arrows and Return go (the browser's grid, list, columns or strip).
    weak var keyTarget: NSResponder?
    var onClose: () -> Void = {}

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                   styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        titlebarAppearsTransparent = true
        minSize = NSSize(width: 320, height: 220)
        contentView = stage
        delegate = self
        setFrameAutosaveName("Vaulthalla Media Preview")
    }

    /// Plays `playback` in the panel, titled with its file's name.
    func show(_ playback: MediaPlayback, poster: NSImage?, over window: NSWindow?) {
        title = playback.item.name
        stage.show(playback, poster: poster)
        if !isVisible, let window, frameAutosaveName.isEmpty || !setFrameUsingName(frameAutosaveName) {
            let frame = window.frame
            setFrameOrigin(NSPoint(x: frame.midX - self.frame.width / 2, y: frame.midY - self.frame.height / 2))
        }
        orderFront(nil)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let flags = event.modifierFlags.intersection([.command, .control, .option])
            if event.keyCode == 53 {
                close()
                return
            }
            if flags.isEmpty, [49, 36, 76, 123, 124, 125, 126].contains(event.keyCode), let keyTarget {
                keyTarget.keyDown(with: event)
                return
            }
        }
        super.sendEvent(event)
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}
