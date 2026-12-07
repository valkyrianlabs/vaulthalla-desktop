import AppKit
import VHNodes

/// The gallery's slideshow (#139): ``FileSlideshow`` on the continuous clock, its controls under the stage, and full
/// screen in a window of its own, as Quick Look does it. It moves the gallery's own selection, so the stage, the strip,
/// Quick Look and the info sidebar follow, and it shows the gallery's renders: never an original.
final class GallerySlideshow: NSObject, NSWindowDelegate {
    private(set) var state: FileSlideshow
    private let preferences: FileBrowserPreferences
    /// Puts a file on the gallery's stage (selects it in the strip).
    var select: (String) -> Void = { _ in }
    /// The slideshow started or stopped playing, or full screen opened or closed: the gallery's prefetch follows.
    var activityChanged: () -> Void = {}
    /// Gives keys back to the gallery once full screen has closed.
    var restoreFocus: () -> Void = {}
    /// Full screen wants renders for a stage this many pixels on its longer side.
    var wantsPixels: (Double) -> Void = { _ in }
    /// The controls under the gallery's stage.
    weak var inlineControls: SlideshowControls?
    /// The window the gallery is in: losing focus to anything but full screen pauses.
    weak var galleryWindow: NSWindow? {
        didSet { if galleryWindow !== oldValue { observeFocus() } }
    }

    private var timer: Task<Void, Never>?
    private var screen: SlideshowWindow?
    private var transitioning = false
    private var exitWhenEntered = false
    private var wasActive = false
    /// The file on the gallery's stage, as last reported.
    private var stageID: String?
    private var focusObservers: [any NSObjectProtocol] = []
    /// What the stage shows, for full screen.
    private var displayed: (item: FileItem?, image: NSImage?, isPicture: Bool) = (nil, nil, false)

    init(preferences: FileBrowserPreferences) {
        self.preferences = preferences
        state = FileSlideshow(interval: preferences.slideshowInterval, clock: ContinuousClock())
        super.init()
    }

    /// Playing or in full screen: the prefetch follows the slideshow's order instead of the strip's.
    var isActive: Bool { state.isPlaying || screen != nil }
    var isFullScreen: Bool { screen != nil }

    // MARK: Playing

    func toggle() {
        if let id = state.toggle() { select(id) }
        changed()
    }

    func pause() {
        guard state.isPlaying else { return }
        state.pause()
        changed()
    }

    /// The previous or next picture by hand (arrow keys while it plays, the full-screen buttons): pauses.
    func step(_ delta: Int) {
        if let id = state.step(delta) { select(id) }
        changed()
    }

    func setInterval(_ interval: Duration) {
        state.setInterval(interval)
        preferences.setSlideshowInterval(state.interval)
        changed()
    }

    /// The gallery's stage moved: the person navigating pauses it; its own advance doesn't. The gallery reports its
    /// focus on every redraw, so only a different file counts.
    func stageMoved(_ id: String?) {
        guard id != stageID else { return }
        stageID = id
        state.show(id)
        changed()
    }

    /// The folder's items changed (a refresh, a filter, a sort).
    func update(order: [String], isSlide: (String) -> Bool, shown: String?) {
        stageID = shown
        state.update(order: order, isSlide: isSlide, shown: shown)
        changed()
    }

    private func changed() {
        reschedule()
        render()
        if isActive != wasActive {
            wasActive = isActive
            activityChanged()
        }
    }

    /// Sleeps until the next picture is due; any change starts over.
    private func reschedule() {
        timer?.cancel()
        timer = nil
        guard let remaining = state.remaining else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: remaining)
            guard !Task.isCancelled else { return }
            self?.advance()
        }
    }

    private func advance() {
        if let id = state.tick() { select(id) }
        changed()
    }

    private func render() {
        inlineControls?.render(state, fullScreen: screen != nil)
        screen?.stage.render(state, item: displayed.item)
    }

    // MARK: Full screen

    func toggleFullScreen() {
        if screen == nil { enterFullScreen() } else { exitFullScreen() }
    }

    /// Opens full screen and plays, from the picture on the stage (or the first one after the selection).
    func enterFullScreen() {
        guard screen == nil, let source = galleryWindow, state.current != nil else { return }
        let window = SlideshowWindow(frame: source.frame)
        window.delegate = self
        window.stage.controls.actions = controlActions
        window.stage.onKey = { [weak self] event in self?.handleFullScreenKey(event) ?? false }
        window.onEscape = { [weak self] in self?.exitFullScreen() }
        window.stage.show(displayed.item, image: displayed.image, isPicture: displayed.isPicture)
        screen = window
        if let screenFrame = (source.screen ?? NSScreen.main)?.frame {
            wantsPixels(Double(max(screenFrame.width, screenFrame.height) * (source.screen?.backingScaleFactor ?? 2)))
        }
        if state.position == nil, let id = state.current {
            // The stage is on something else (a folder): the slideshow's picture first.
            state.show(id)
            select(id)
        }
        if !state.isPlaying, state.canPlay { _ = state.play() }
        transitioning = true
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(window.stage)
        window.toggleFullScreen(nil)
        changed()
    }

    /// Leaves full screen (Escape, ⌥⌘Y, the exit button): back to the gallery, paused, on the picture last shown.
    func exitFullScreen() {
        guard let screen else { return }
        if transitioning {
            exitWhenEntered = true
        } else if screen.styleMask.contains(.fullScreen) {
            transitioning = true
            screen.toggleFullScreen(nil)
        } else {
            closeScreen()
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        transitioning = false
        if exitWhenEntered {
            exitWhenEntered = false
            exitFullScreen()
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        transitioning = false
        closeScreen()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        transitioning = false
        closeScreen()
    }

    func windowWillClose(_ notification: Notification) {
        // ⌘W or the system closing it: tidy up as if it left full screen.
        guard (notification.object as? NSWindow) === screen else { return }
        transitioning = false
        closeScreen()
    }

    func windowDidResignKey(_ notification: Notification) { focusChanged() }

    private func closeScreen() {
        guard let window = screen else { return }
        screen = nil
        exitWhenEntered = false
        window.delegate = nil
        window.stage.stopAutoHide()
        window.orderOut(nil)
        window.close()
        state.pause()
        galleryWindow?.makeKeyAndOrderFront(nil)
        restoreFocus()
        changed()
    }

    // MARK: The stage

    /// What the gallery's stage shows now (a better render arriving too), mirrored in full screen.
    func display(_ item: FileItem?, image: NSImage?, isPicture: Bool) {
        displayed = (item, image, isPicture)
        guard let screen else { return }
        screen.stage.show(item, image: image, isPicture: isPicture)
        screen.stage.render(state, item: item)
    }

    /// The gallery is going away (another view, another folder): stop, and close full screen without animating.
    func end() {
        timer?.cancel()
        timer = nil
        state.pause()
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        focusObservers = []
        if let window = screen {
            screen = nil
            window.delegate = nil
            window.stage.stopAutoHide()
            window.close()
        }
    }

    // MARK: Keys and focus

    private var controlActions: SlideshowControls.Actions {
        .init(toggle: { [weak self] in self?.toggle() },
              step: { [weak self] delta in self?.step(delta) },
              interval: { [weak self] interval in self?.setInterval(interval) },
              fullScreen: { [weak self] in self?.toggleFullScreen() })
    }

    /// The actions for the controls under the stage.
    var inlineActions: SlideshowControls.Actions { controlActions }

    /// Keys in full screen: Space plays or pauses, ← → move, Escape and ⌥⌘Y leave.
    private func handleFullScreenKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == [.command, .option], event.charactersIgnoringModifiers?.lowercased() == "y" {
            exitFullScreen()
            return true
        }
        guard flags.isEmpty else { return false }
        switch event.keyCode {
        case 49: toggle()
        case 123: step(-1)
        case 124: step(1)
        case 53: exitFullScreen()
        default: return false
        }
        return true
    }

    private func observeFocus() {
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        focusObservers = []
        // Out of a window (the gallery going away) there is nothing to watch.
        guard let galleryWindow else { return }
        let center = NotificationCenter.default
        focusObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        })
        focusObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: galleryWindow,
                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.focusChanged() }
        })
    }

    /// A window lost focus: pause unless the key window is still the gallery's or full screen (entering full screen
    /// moves focus between the two).
    private func focusChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !transitioning, state.isPlaying else { return }
            let key = NSApp.keyWindow
            if !NSApp.isActive || key == nil || (key !== galleryWindow && key !== screen) { pause() }
        }
    }
}

// MARK: - Controls

/// Play or pause, the interval and full screen; in full screen also previous and next, the picture's name and place.
/// Each control has a label for VoiceOver and is reached with Tab when keyboard navigation is on.
final class SlideshowControls: NSStackView {
    struct Actions {
        var toggle: () -> Void
        var step: (Int) -> Void
        var interval: (Duration) -> Void
        var fullScreen: () -> Void
    }

    enum Style { case inline, fullScreen }

    var actions: Actions?
    private let style: Style
    private let previous = NSButton()
    private let play = NSButton()
    private let next = NSButton()
    private let interval = NSPopUpButton(frame: .zero, pullsDown: false)
    private let screen = NSButton()
    private let caption = NSTextField(labelWithString: "")

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = style == .inline ? 2 : 10
        alignment = .centerY
        let pointSize: CGFloat = style == .inline ? 12 : 15
        for (button, symbol, action) in [(previous, "backward.fill", #selector(previousTapped)),
                                         (play, "play.fill", #selector(playTapped)),
                                         (next, "forward.fill", #selector(nextTapped)),
                                         (screen, "arrow.up.left.and.arrow.down.right", #selector(screenTapped))] {
            button.isBordered = false
            button.bezelStyle = .accessoryBarAction
            button.imagePosition = .imageOnly
            button.symbolConfiguration = .init(pointSize: pointSize, weight: .medium)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.contentTintColor = style == .inline ? .secondaryLabelColor : .white
            button.target = self
            button.action = action
            button.widthAnchor.constraint(equalToConstant: style == .inline ? 24 : 32).isActive = true
        }
        previous.setAccessibilityLabel("Previous Picture")
        previous.toolTip = "Previous picture (←)"
        next.setAccessibilityLabel("Next Picture")
        next.toolTip = "Next picture (→)"

        interval.isBordered = style == .fullScreen
        interval.controlSize = style == .inline ? .small : .regular
        interval.font = .systemFont(ofSize: style == .inline ? 11 : 12)
        for option in FileSlideshow.intervals {
            interval.addItem(withTitle: option.formatted(.units(allowed: [.seconds], width: .abbreviated)))
            interval.lastItem?.representedObject = Int(option.components.seconds)
        }
        interval.target = self
        interval.action = #selector(intervalChosen)
        interval.setAccessibilityLabel("Slideshow Interval")
        interval.toolTip = "How long each picture shows"

        caption.font = .systemFont(ofSize: 12, weight: .medium)
        caption.textColor = .white
        caption.lineBreakMode = .byTruncatingMiddle
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        caption.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true

        switch style {
        case .inline:
            screen.setAccessibilityLabel("Play Slideshow in Full Screen")
            screen.toolTip = "Play a slideshow in full screen (⌥⌘Y)"
            for view in [play, interval, screen] as [NSView] { addArrangedSubview(view) }
        case .fullScreen:
            screen.image = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: nil)
            screen.setAccessibilityLabel("Exit Full Screen")
            screen.toolTip = "Exit full screen (Esc)"
            for view in [previous, play, next, caption, interval, screen] as [NSView] { addArrangedSubview(view) }
            setCustomSpacing(18, after: next)
            setCustomSpacing(18, after: caption)
        }
    }

    required init?(coder: NSCoder) { nil }

    func render(_ state: FileSlideshow, fullScreen: Bool, name: String? = nil) {
        let playing = state.isPlaying
        play.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: nil)
        play.setAccessibilityLabel(playing ? "Pause Slideshow" : "Play Slideshow")
        play.toolTip = style == .inline
            ? (playing ? "Pause the slideshow (Space)" : "Play a slideshow of this folder's pictures")
            : (playing ? "Pause (Space)" : "Play (Space)")
        play.contentTintColor = style == .inline
            ? (playing ? NSColor(srgbRed: 0.13, green: 0.83, blue: 0.93, alpha: 1) : .secondaryLabelColor) : .white
        play.isEnabled = state.canPlay
        previous.isEnabled = !state.slides.isEmpty
        next.isEnabled = !state.slides.isEmpty
        screen.isEnabled = fullScreen || state.current != nil
        let seconds = Int(state.interval.components.seconds)
        if let item = interval.itemArray.first(where: { $0.representedObject as? Int == seconds }) {
            interval.select(item)
        }
        interval.isEnabled = state.canPlay
        if style == .fullScreen {
            var parts = [name ?? ""]
            if let position = state.position { parts.append("\(position.number) of \(position.of)") }
            caption.stringValue = parts.filter { !$0.isEmpty }.joined(separator: "  ·  ")
        }
    }

    @objc private func previousTapped() { actions?.step(-1) }
    @objc private func playTapped() { actions?.toggle() }
    @objc private func nextTapped() { actions?.step(1) }
    @objc private func screenTapped() { actions?.fullScreen() }

    @objc private func intervalChosen() {
        guard let seconds = interval.selectedItem?.representedObject as? Int else { return }
        actions?.interval(.seconds(seconds))
    }
}

// MARK: - Full screen

/// Full screen's own window, in a Space of its own like Quick Look's: black, the picture filling the screen, the
/// controls in a bar that fades while the slideshow plays and the pointer rests.
final class SlideshowWindow: NSWindow {
    let stage = SlideshowStageView()

    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        title = "Slideshow"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
        isRestorable = false
        tabbingMode = .disallowed
        collectionBehavior = [.fullScreenPrimary]
        backgroundColor = .black
        appearance = NSAppearance(named: .darkAqua)
        contentView = stage
        initialFirstResponder = stage
    }

    /// Escape when a control has the keys (the stage handles it itself otherwise).
    var onEscape: () -> Void = {}

    override func cancelOperation(_ sender: Any?) { onEscape() }
}

/// Full screen's content: the picture, and the controls' bar at the bottom.
final class SlideshowStageView: NSView {
    let picture = PassiveImageView()
    let controls = SlideshowControls(style: .fullScreen)
    private let bar = NSVisualEffectView()
    var onKey: ((NSEvent) -> Bool)?
    private var autoHides = false
    private var hideTimer: Task<Void, Never>?
    private var name: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        setAccessibilityRole(.group)
        setAccessibilityLabel("Slideshow")
        picture.imageAlignment = .alignCenter
        picture.setAccessibilityRole(.image)
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 12
        bar.layer?.masksToBounds = true
        for view in [picture, bar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        controls.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(controls)
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: topAnchor),
            picture.leadingAnchor.constraint(equalTo: leadingAnchor),
            picture.trailingAnchor.constraint(equalTo: trailingAnchor),
            picture.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -36),
            bar.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            controls.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8),
            controls.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            controls.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            controls.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        revealControls()
        super.keyDown(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { revealControls() }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        revealControls()
    }

    func show(_ item: FileItem?, image: NSImage?, isPicture: Bool) {
        name = item?.name
        picture.image = image
        picture.imageScaling = isPicture ? .scaleProportionallyUpOrDown : .scaleProportionallyDown
        picture.setAccessibilityLabel(item?.name)
    }

    func render(_ state: FileSlideshow, item: FileItem?) {
        controls.render(state, fullScreen: true, name: item?.name ?? name)
        let hides = state.isPlaying
        if hides != autoHides {
            autoHides = hides
            revealControls()
        }
    }

    /// Shows the bar; while playing it fades again after three seconds without the pointer moving.
    func revealControls() {
        hideTimer?.cancel()
        hideTimer = nil
        if bar.alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                bar.animator().alphaValue = 1
            }
        }
        guard autoHides else { return }
        hideTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.fadeControls()
        }
    }

    private func fadeControls() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.4
            bar.animator().alphaValue = 0
        }
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    func stopAutoHide() {
        hideTimer?.cancel()
        hideTimer = nil
    }
}
