public import AppKit
import IOKit.ps
import Metal
import QuartzCore
import Synchronization

/// Something that draws itself into a texture and moves with time.
@MainActor
protocol Painter: AnyObject {
    var isMoving: Bool { get }
    func step(_ elapsed: Double)
    func settle()
    /// The view's size in points, before anything is laid out for it.
    func resize(width: Double, height: Double)
    /// One frame took the GPU so long, at `rate` frames a second. True when the next ones are to be cheaper or dearer.
    func drew(in seconds: Double, rate: Int) -> Bool
    /// What it may ask for of the frames and the pixels there are.
    func framesPerSecond(_ wanted: Int) -> Int
    var pixelScale: Double { get }
    var debugNote: String { get }
    /// `headroom`: how far above SDR white the output may go; 1 is SDR.
    func draw(into output: any MTLTexture, scale: Double, headroom: Double, commands: any MTLCommandBuffer)
}

extension Painter {
    func drew(in seconds: Double, rate: Int) -> Bool { false }
    func framesPerSecond(_ wanted: Int) -> Int { wanted }
    var pixelScale: Double { 1 }
    var debugNote: String { "" }
}

extension FlowRenderer: Painter {}

extension HeaderArtRenderer: Painter {
    /// The backdrop drifts; half the frames are enough for that and for a change of its light, not for what goes round the ring.
    var isMoving: Bool { sweep != nil }
    func resize(width: Double, height: Double) {}
    func draw(into output: any MTLTexture, scale: Double, headroom: Double, commands: any MTLCommandBuffer) {
        draw(into: output, scale: scale, commands: commands)
    }
}

/// The layer both views draw into. It asks for frames only while there is a reason to: see ``FlowPlayback``.
@MainActor
class MetalCanvas: NSView {
    private var painter: (any Painter)?
    private var gpu: FlowGPU?
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var conditions = FlowPlayback.Conditions()
    private var mode = FlowPlayback.Mode.paused
    private var needsStill = true
    private var batteryChecked: CFTimeInterval = -.infinity
    private let slots = DispatchSemaphore(value: FlowRenderer.inFlight)
    private let unshown = UnshownFrames()
    private let spent = GPUTime()
    private var loading: Task<Void, Never>?
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    /// Asks for light above SDR white on a display that has it (``FlowRange``).
    private let mayBeBright: Bool
    private var isBright = false
    var reduceMotion = false { didSet { if oldValue != reduceMotion { conditionsChanged() } } }

    /// The host scrolled it away or covered it: no frames until it is back.
    var isHeld = false { didSet { if oldValue != isHeld { conditionsChanged() } } }

    /// More pixels than this are not worth their heat: larger views are drawn a little smaller and scaled up.
    static let maximumPixels = 3840.0 * 2400

    init(mayBeBright: Bool = false, make: @escaping @MainActor (FlowGPU) -> any Painter) {
        self.mayBeBright = mayBeBright
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        loading = Task { [weak self] in
            guard let gpu = await FlowGPU.shared.value, let self, !Task.isCancelled else { return }
            self.gpu = gpu
            metalLayer.device = gpu.device
            painter = make(gpu)
            painter?.resize(width: bounds.width, height: bounds.height)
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

    /// Somebody can see it, in front or beside another window.
    var isSeen: Bool { conditions.isVisible }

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
        conditions.isVisible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor && !isHeld
        // A sheet or popover takes the key window; the page behind it is still the active one.
        conditions.isWindowActive = NSApp?.isActive == true && window.map { $0.isMainWindow || $0.isKeyWindow || $0.attachedSheet != nil } == true
        conditions.reduceMotion = reduceMotion
        conditions.lowPowerMode = info.isLowPowerModeEnabled
        conditions.isHot = info.thermalState == .serious || info.thermalState == .critical
        conditions.maximumFramesPerSecond = window?.screen?.maximumFramesPerSecond ?? 60
        checkBattery()
        chooseRange()
        apply()
    }

    /// Half-float drawables above white only while the display can show them and the Mac isn't saving power.
    private func chooseRange() {
        let potential = Double(window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        let next = mayBeBright && FlowRange.isWanted(potential: potential, lowPowerMode: conditions.lowPowerMode, isHot: conditions.isHot)
        guard next != isBright else { return }
        isBright = next
        metalLayer.pixelFormat = next ? FlowGPU.brightFormat : FlowGPU.outputFormat
        metalLayer.colorspace = CGColorSpace(name: next ? CGColorSpace.extendedSRGB : CGColorSpace.sRGB)
        metalLayer.wantsExtendedDynamicRangeContent = next
        needsStill = true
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
        var next = FlowPlayback.mode(conditions, isMoving: painter.isMoving)
        if case .playing(let rate) = next { next = .playing(framesPerSecond: painter.framesPerSecond(rate)) }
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
        if case .playing(let rate) = mode, let seconds = spent.take() {
            let scale = painter.pixelScale
            if painter.drew(in: seconds, rate: rate), painter.pixelScale != scale { resized() }
        }
        #if DEBUG
        let begun = CACurrentMediaTime(), drawn = draw()
        FrameCount.shared.add(self, drawn: drawn, seconds: CACurrentMediaTime() - begun, gpu: spent.last, note: painter.debugNote)
        #else
        draw()
        #endif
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
        let scale = backing * min(1, (Self.maximumPixels / pixels).squareRoot()) * (painter?.pixelScale ?? 1)
        metalLayer.contentsScale = scale
        painter?.resize(width: bounds.width, height: bounds.height)
        metalLayer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        // A playing view draws at its next tick; one that holds still has to be asked.
        if case .playing = mode { return }
        needsStill = true
        apply()
    }

    @discardableResult
    private func draw(waiting: Bool = false) -> Bool {
        guard let gpu, let painter, metalLayer.drawableSize.width > 0 else { return false }
        // `nextDrawable` holds the main thread until the display gives one back, for a whole refresh at a time: with one on
        // screen and two on their way there is none to give, so this frame is skipped instead.
        guard waiting || unshown.hasRoom(now: CACurrentMediaTime()) else { return false }
        // A GPU that is behind skips a frame rather than holding the main thread.
        guard slots.wait(timeout: waiting ? .now() + 0.25 : .now()) == .success else { return false }
        guard let drawable = metalLayer.nextDrawable(), let commands = gpu.queue.makeCommandBuffer() else {
            slots.signal()
            return false
        }
        // What the display gives now: it falls with the brightness setting and the light in the room.
        let headroom = isBright ? Double(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1) : 1
        painter.draw(into: drawable.texture, scale: metalLayer.contentsScale, headroom: headroom, commands: commands)
        commands.addCompletedHandler { [slots, spent] done in
            slots.signal()
            spent.add(done.gpuEndTime - done.gpuStartTime)
        }
        unshown.sent(now: CACurrentMediaTime())
        drawable.addPresentedHandler { [unshown] _ in unshown.shown() }
        commands.present(drawable)
        commands.commit()
        return true
    }

    /// The picture as it is, drawn again into memory (``FlowCapture``).
    fileprivate func picture() -> CGImage? {
        let size = (width: Int(metalLayer.drawableSize.width), height: Int(metalLayer.drawableSize.height))
        guard let gpu, let painter, size.width > 0, size.height > 0, let commands = gpu.queue.makeCommandBuffer(),
              let texture = gpu.readableTarget(width: size.width, height: size.height) else { return nil }
        painter.draw(into: texture, scale: metalLayer.contentsScale, headroom: 1, commands: commands)
        commands.commit()
        commands.waitUntilCompleted()
        let row = size.width * 4
        var bytes = [UInt8](repeating: 0, count: row * size.height)
        texture.getBytes(&bytes, bytesPerRow: row, from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        return CGContext(data: &bytes, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: row,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)?.makeImage()
    }

    func stop() {
        loading?.cancel()
        link?.invalidate()
        link = nil
        NotificationCenter.default.removeObserver(self)
    }

    /// Decoration takes no clicks; ``FlowCanvas`` does.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// What the last frames took the GPU. Written on a thread of Metal's.
final class GPUTime: Sendable {
    private let state = Mutex<(next: Double?, last: Double)>((nil, 0))
    func add(_ seconds: Double) { state.withLock { $0 = (max($0.next ?? 0, seconds), seconds) } }
    /// The dearest since it was last asked.
    func take() -> Double? { state.withLock { let next = $0.next; $0.next = nil; return next } }
    var last: Double { state.withLock { $0.last } }
}

/// Frames sent to the display that it hasn't shown. The handler that counts down runs on a thread of Metal's.
final class UnshownFrames: Sendable {
    private let state = Mutex((count: 0, last: CFTimeInterval.zero))

    /// Room for another. A count that stayed up for a quarter of a second is a handler that never came (the window went
    /// away under a frame): it starts again rather than holding the picture still for good.
    func hasRoom(now: CFTimeInterval) -> Bool {
        state.withLock { state in
            if state.count >= 2, now - state.last > 0.25 { state.count = 0 }
            return state.count < 2
        }
    }

    func sent(now: CFTimeInterval) { state.withLock { $0 = ($0.count + 1, now) } }
    func shown() { state.withLock { $0.count = max($0.count - 1, 0) } }
}

#if DEBUG
/// `-VHDebugFrames YES`: what each view really does, once a second, on standard error.
@MainActor
private final class FrameCount {
    static let shared = FrameCount()
    private let isOn = UserDefaults.standard.bool(forKey: "VHDebugFrames")
    private var counts: [ObjectIdentifier: (since: CFTimeInterval, frames: Int, busy: Double, gpu: Double)] = [:]

    func add(_ view: MetalCanvas, drawn: Bool, seconds: Double, gpu: Double, note: String) {
        guard isOn else { return }
        let now = CACurrentMediaTime()
        var one = counts[ObjectIdentifier(view)] ?? (now, 0, 0, 0)
        one.gpu += gpu
        one.frames += drawn ? 1 : 0
        one.busy += seconds
        if now - one.since >= 1 {
            let words = String(format: "VHDebugFrames %@ %.1f fps, %.2f ms on the main thread and %.2f ms on the GPU a frame%@\n", "\(type(of: view))",
                               Double(one.frames) / (now - one.since), one.busy / Double(max(one.frames, 1)) * 1000, one.gpu / Double(max(one.frames, 1)) * 1000, note)
            FileHandle.standardError.write(Data(words.utf8))
            one = (now, 0, 0, 0)
        }
        counts[ObjectIdentifier(view)] = one
    }
}
#endif

/// For a window that draws itself into a picture (`CALayer.render(in:)`): Metal's layers come out empty there, so each gets
/// its picture as an ordinary layer on top.
@MainActor
public enum FlowCapture {
    public static func freeze(in view: NSView) {
        if !view.isHidden, let canvas = view as? MetalCanvas, let layer = canvas.layer, let image = canvas.picture() {
            let still = CALayer()
            still.frame = layer.bounds
            still.contents = image
            layer.addSublayer(still)
        }
        view.subviews.forEach(freeze)
    }
}
