import AppKit
import IOKit.ps
import Metal
import QuartzCore

/// Something that draws itself into a texture and moves with time.
@MainActor
protocol Painter: AnyObject {
    var isMoving: Bool { get }
    func step(_ elapsed: Double)
    func settle()
    func draw(into output: any MTLTexture, scale: Double, commands: any MTLCommandBuffer)
}

extension FlowRenderer: Painter {}

extension HeaderArtRenderer: Painter {
    /// The backdrop only ever drifts; half the frames are enough for it, a change included.
    var isMoving: Bool { false }
}

/// The layer both views draw into. It asks for frames only while there is a reason to: see ``FlowPlayback``.
@MainActor
final class MetalCanvas: NSView {
    private var painter: (any Painter)?
    private var gpu: FlowGPU?
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var conditions = FlowPlayback.Conditions()
    private var mode = FlowPlayback.Mode.paused
    private var needsStill = true
    private var batteryChecked: CFTimeInterval = -.infinity
    private let slots = DispatchSemaphore(value: FlowRenderer.inFlight)
    private var loading: Task<Void, Never>?
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    var onClick: ((SIMD2<Double>) -> Void)?
    var reduceMotion = false { didSet { if oldValue != reduceMotion { conditionsChanged() } } }

    /// More pixels than this are not worth their heat: larger views are drawn a little smaller and scaled up.
    static let maximumPixels = 3840.0 * 2400

    init(make: @escaping @MainActor (FlowGPU) -> any Painter) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        loading = Task { [weak self] in
            guard let gpu = await FlowGPU.shared.value, let self, !Task.isCancelled else { return }
            self.gpu = gpu
            metalLayer.device = gpu.device
            painter = make(gpu)
            conditionsChanged()
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.pixelFormat = FlowGPU.outputFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
        // #060B11, so there is no flash before the first frame.
        layer.backgroundColor = CGColor(srgbRed: 6 / 255, green: 11 / 255, blue: 17 / 255, alpha: 1)
        return layer
    }

    override var isOpaque: Bool { true }

    // MARK: When to draw

    /// The figures changed: a view that holds still draws its new still.
    func contentChanged() {
        needsStill = true
        conditionsChanged()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        link?.invalidate()
        link = nil
        guard let window else { return }
        let link = displayLink(target: self, selector: #selector(tick))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didChangeScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(conditionsChanged), name: name, object: window)
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(conditionsChanged), name: name, object: nil)
        }
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            // Posted on any thread.
            NotificationCenter.default.addObserver(self, selector: #selector(systemChanged), name: name, object: nil)
        }
        conditionsChanged()
    }

    override func viewDidHide() { super.viewDidHide(); conditionsChanged() }
    override func viewDidUnhide() { super.viewDidUnhide(); conditionsChanged() }

    @objc private nonisolated func systemChanged() { Task { @MainActor [weak self] in self?.conditionsChanged() } }

    @objc private func conditionsChanged() {
        let info = ProcessInfo.processInfo
        conditions.isVisible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
        // A sheet or popover takes the key window; the page behind it is still the active one.
        conditions.isWindowActive = NSApp?.isActive == true && window.map { $0.isMainWindow || $0.isKeyWindow || $0.attachedSheet != nil } == true
        conditions.reduceMotion = reduceMotion
        conditions.lowPowerMode = info.isLowPowerModeEnabled
        conditions.isHot = info.thermalState == .serious || info.thermalState == .critical
        conditions.maximumFramesPerSecond = window?.screen?.maximumFramesPerSecond ?? 60
        checkBattery()
        apply()
    }

    private func checkBattery() {
        let now = CACurrentMediaTime()
        guard now - batteryChecked > 30 else { return }
        batteryChecked = now
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        conditions.onBattery = source == kIOPSBatteryPowerValue
    }

    private func apply() {
        guard let painter, let link else { return }
        let next = FlowPlayback.mode(conditions, isMoving: painter.isMoving)
        if next != mode {
            // Coming to rest: one composed frame, so no change stays half done.
            if next == .still || next == .paused { needsStill = true }
            mode = next
            if case .playing(let rate) = next {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(min(rate, 30)), maximum: Float(rate), preferred: Float(rate))
            }
        }
        switch mode {
        case .playing:
            if link.isPaused { lastTimestamp = nil; link.isPaused = false }
        case .paused:
            link.isPaused = true
            if needsStill, conditions.isVisible { drawStill() }
        case .still:
            link.isPaused = true
            if needsStill { drawStill() }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let painter else { return }
        painter.step(lastTimestamp.map { link.timestamp - $0 } ?? 0)
        lastTimestamp = link.timestamp
        needsStill = false
        draw()
        checkBattery()
        apply()
    }

    private func drawStill() {
        guard let painter, bounds.width > 0, bounds.height > 0 else { return }
        painter.settle()
        if draw(waiting: true) { needsStill = false }
    }

    // MARK: Drawing

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        resized()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resized()
    }

    private func resized() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let backing = Double(window?.backingScaleFactor ?? 2), pixels = bounds.width * bounds.height * backing * backing
        let scale = backing * min(1, (Self.maximumPixels / pixels).squareRoot())
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        // A playing view draws at its next tick; one that holds still has to be asked.
        if case .playing = mode { return }
        needsStill = true
        apply()
    }

    @discardableResult
    private func draw(waiting: Bool = false) -> Bool {
        guard let gpu, let painter, metalLayer.drawableSize.width > 0 else { return false }
        // A GPU that is behind skips a frame rather than holding the main thread.
        guard slots.wait(timeout: waiting ? .now() + 0.25 : .now()) == .success else { return false }
        guard let drawable = metalLayer.nextDrawable(), let commands = gpu.queue.makeCommandBuffer() else {
            slots.signal()
            return false
        }
        painter.draw(into: drawable.texture, scale: metalLayer.contentsScale, commands: commands)
        commands.addCompletedHandler { [slots] _ in slots.signal() }
        commands.present(drawable)
        commands.commit()
        return true
    }

    func stop() {
        loading?.cancel()
        link?.invalidate()
        link = nil
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Clicks

    override func mouseUp(with event: NSEvent) {
        guard let onClick, bounds.width > 0, bounds.height > 0 else { return super.mouseUp(with: event) }
        let p = convert(event.locationInWindow, from: nil)
        onClick(SIMD2(p.x / bounds.width, 1 - p.y / bounds.height))
    }

    override func hitTest(_ point: NSPoint) -> NSView? { onClick == nil ? nil : super.hitTest(point) }
}
