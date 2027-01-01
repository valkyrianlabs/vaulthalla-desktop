import AppKit

/// The realm's own view: pointer, trackpad, keys and VoiceOver, turned into calls on the simulation. The rules are in
/// ``FlowSimulation`` and ``FlowTargets``, tested without a view.
@MainActor
final class FlowCanvas: MetalCanvas {
    @MainActor private final class Holder { var renderer: FlowRenderer?, scene = FlowScene(), corner = SIMD2<Double>.zero, memory: FlowMemory?, look = FlowLook() }

    var zoomsOnScroll = true
    var onOpen: ((FlowNode.ID) -> Bool)?
    weak var navigator: FlowNavigator?
    var corner = CGSize.zero {
        didSet {
            guard corner != oldValue else { return }
            holder.corner = SIMD2(corner.width, corner.height)
            renderer?.corner = holder.corner
            contentChanged()
        }
    }

    /// What the host laid over the view, in points from the top left.
    var cover: CGRect? {
        didSet {
            guard cover != oldValue else { return }
            renderer?.cover = cover
            contentChanged()
        }
    }

    /// Where places are kept between runs of the app.
    var memory: FlowMemory? { get { holder.memory } set { holder.memory = newValue } }

    /// The realm as it was last on screen. The app has one, and its page is made anew on every visit.
    private static var last: (scene: FlowScene, layout: RealmLayout, names: FlowWords.Usual)?

    /// What macOS was asked for.
    var look: FlowLook {
        get { holder.look }
        set {
            guard newValue != holder.look else { return }
            holder.look = newValue
            renderer?.look = newValue
            contentChanged()
        }
    }

    /// How long what happened stands in a picture that holds still.
    static let eventsStand = Duration.seconds(6)
    private var dismissal: Task<Void, Never>?

    private let holder: Holder
    private var renderer: FlowRenderer? { holder.renderer }
    private var reported: (selected: FlowNode.ID?, focused: FlowNode.ID?) = (nil, nil)
    private var dragged = false
    private var elements: [FlowNode.ID: NodeElement] = [:]

    init() {
        let holder = Holder()
        self.holder = holder
        super.init(mayBeBright: true) { gpu in
            let renderer = FlowRenderer(gpu: gpu)
            renderer.corner = holder.corner
            renderer.look = holder.look
            if let last = Self.last {
                renderer.recall(last.names)
                renderer.resume(last.scene, layout: last.layout)
            } else if let kept = holder.memory?.kept {
                renderer.recall(RealmLayout(kept.layout))
                renderer.recall(kept.names)
            }
            renderer.show(holder.scene)
            Self.remember(holder, renderer)
            Self.follow(holder, renderer)
            holder.renderer = renderer
            return renderer
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Servers, vaults and transfers")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    private static func follow(_ holder: Holder, _ renderer: FlowRenderer) {
        renderer.onNames = { [weak holder, weak renderer] in if let holder, let renderer { remember(holder, renderer) } }
    }

    private static func remember(_ holder: Holder, _ renderer: FlowRenderer) {
        last = (holder.scene, renderer.simulation.layout, renderer.names)
        holder.memory?.keep(.init(layout: renderer.simulation.layout.memory, names: renderer.names))
    }

    /// What just happened, each shown once.
    func play(_ events: [FlowEvent]) {
        // Nobody sees a hidden window, and it isn't news any more when they come back: how things stand then says it. One that
        // is seen behind another holds still and says it as a still does.
        guard let renderer, !events.isEmpty, isSeen else { return }
        #if DEBUG
        // `-VHDebugHomeEventHold 0.4`: what happened stands still so many seconds in, for a picture of it.
        if let hold = UserDefaults.standard.object(forKey: "VHDebugHomeEventHold") { renderer.holdEvents(at: (hold as? NSString)?.doubleValue ?? 0) }
        #endif
        renderer.play(events)
        contentChanged()
        // A picture that holds still says it beside its place for a while, then is drawn without.
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: Self.eventsStand)
            guard !Task.isCancelled, let self, self.renderer?.showsEventsAtRest == true else { return }
            self.renderer?.dismissEvents()
            self.contentChanged()
        }
    }

    func show(_ scene: FlowScene) {
        guard scene != holder.scene else { return }
        let nodes = holder.scene.nodes.map(\.id)
        holder.scene = scene
        if let renderer {
            renderer.show(scene)
            Self.remember(holder, renderer)
        }
        changed()
        if nodes != scene.nodes.map(\.id) { NSAccessibility.post(element: self, notification: .layoutChanged) }
    }

    /// Draws what changed, and tells the host when the selection did: later, because this may run inside its own update.
    private func changed() {
        contentChanged()
        guard let simulation = renderer?.simulation else { return }
        let selected = simulation.selected, focused = simulation.focus
        if selected != reported.selected || focused != reported.focused {
            let place = selected.flatMap { simulation.restingPlace($0) }.map { CGPoint(x: $0.x, y: $0.y) }
            Task { [weak self] in self?.navigator?.report(selected: selected, place: place, focused: focused) }
        }
        guard selected != reported.selected else { reported.focused = focused; return }
        reported = (selected, focused)
        if let selected { NSAccessibility.post(element: element(selected), notification: .focusedUIElementChanged) }
    }

    // MARK: The host's hand

    func choose(_ id: FlowNode.ID?) {
        renderer?.select(id)
        changed()
    }

    func fly(to id: FlowNode.ID?) {
        renderer?.focus(on: id)
        changed()
        NSAccessibility.post(element: self, notification: .layoutChanged)
        // The keys go on from here: Escape flies back.
        window?.makeFirstResponder(self)
    }

    /// How much of the realm something laid over `rect` would hide.
    func hidden(by rect: CGRect) -> Double {
        guard bounds.width > 0, bounds.height > 0 else { return 0 }
        return renderer?.simulation.hidden(by: .init(rect, in: bounds.size)) ?? 0
    }

    // MARK: Pointer

    /// Where an event is, 0 to 1 from the top left.
    private func point(_ event: NSEvent) -> SIMD2<Double>? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        return SIMD2(p.x / bounds.width, 1 - p.y / bounds.height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) && !isHidden ? self : nil }

    override func mouseMoved(with event: NSEvent) { hover(point(event)) }
    override func mouseEntered(with event: NSEvent) { hover(point(event)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }
    override func cursorUpdate(with event: NSEvent) { hover(point(event)) }

    private func hover(_ point: SIMD2<Double>?) {
        guard let renderer else { return }
        // Somebody who wants nothing to move gets no light that follows, and nothing that leans.
        if !reduceMotion { renderer.point(at: point) }
        let id = point.flatMap { renderer.node(at: $0) }
        (id == nil ? NSCursor.arrow : .pointingHand).set()
        guard id != renderer.simulation.hovered else { return }
        renderer.hover(id)
        changed()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let renderer, bounds.height > 0, renderer.pan(by: SIMD2(event.deltaX, event.deltaY) / bounds.height) else { return }
        dragged = true
        changed()
    }

    override func mouseUp(with event: NSEvent) {
        guard let renderer, let point = point(event), !dragged else { return }
        let id = renderer.node(at: point)
        if event.clickCount == 2 {
            if let id { open(id) } else { back() }
        } else if event.clickCount == 1 {
            renderer.select(id)
        }
        changed()
    }

    override func magnify(with event: NSEvent) { zoom(by: 1 + event.magnification, event) }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 220 : event.scrollingDeltaY / 14
        guard zoomsOnScroll, delta != 0, zoom(by: exp(delta), event) else { return super.scrollWheel(with: event) }
    }

    @discardableResult
    private func zoom(by factor: Double, _ event: NSEvent) -> Bool {
        guard let renderer, let point = point(event), renderer.zoom(by: factor, at: point) else { return false }
        changed()
        return true
    }

    /// The host's to open; what it has no page for is flown to.
    private func open(_ id: FlowNode.ID) {
        if onOpen?(id) != true { lookInside(id) }
    }

    /// Flies to a server, or back when it is already there.
    private func lookInside(_ id: FlowNode.ID) {
        guard let renderer, let node = holder.scene.nodes.first(where: { $0.id == id }), FlowSimulation.canFocus(node.kind) else { return }
        renderer.focus(on: renderer.simulation.focus == id ? nil : id)
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    /// One step back: out of the zoom, then from the server, then nothing selected. False when there was nothing to undo.
    @discardableResult
    private func back() -> Bool {
        guard let renderer else { return false }
        let now = renderer.simulation
        if now.zoom != 1 { renderer.resetZoom() } else if now.focus != nil { renderer.focus(on: nil) }
        else if now.selected != nil { renderer.select(nil) } else { return false }
        return true
    }

    // MARK: Keys

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard let renderer, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        let now = renderer.simulation, targets = now.targets
        var next: FlowNode.ID?
        switch event.specialKey {
        case .leftArrow: next = now.selected.map { targets.next(.left, from: $0) } ?? targets.step(1, from: nil)
        case .rightArrow: next = now.selected.map { targets.next(.right, from: $0) } ?? targets.step(1, from: nil)
        case .upArrow: next = now.selected.map { targets.next(.up, from: $0) } ?? targets.step(1, from: nil)
        case .downArrow: next = now.selected.map { targets.next(.down, from: $0) } ?? targets.step(1, from: nil)
        case .tab, .backTab:
            let isBack = event.specialKey == .backTab || event.modifierFlags.contains(.shift)
            guard let id = targets.step(isBack ? -1 : 1, from: now.selected) else {
                // Past either end Tab goes on to the next control.
                if isBack { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
                return
            }
            next = id
        case .carriageReturn, .enter:
            guard let selected = now.selected else { return super.keyDown(with: event) }
            open(selected)
        default:
            if event.charactersIgnoringModifiers == " ", let selected = now.selected {
                lookInside(selected)
                break
            }
            guard event.keyCode == 53, back() else { return super.keyDown(with: event) }  // Escape
        }
        if let next { renderer.select(next) }
        changed()
    }

    // MARK: VoiceOver

    /// One node, where it stands, with its summary. Pressing selects it.
    private final class NodeElement: NSAccessibilityElement {
        var press: (() -> Void)?
        override func accessibilityPerformPress() -> Bool { press?(); return press != nil }
    }

    private func element(_ id: FlowNode.ID) -> NodeElement {
        if let element = elements[id] { return element }
        let element = NodeElement()
        element.setAccessibilityRole(.button)
        element.setAccessibilityParent(self)
        element.setAccessibilityIdentifier(id)
        element.press = { [weak self] in
            self?.renderer?.select(id)
            self?.changed()
        }
        elements[id] = element
        return element
    }

    override func accessibilityChildren() -> [Any]? {
        // Before the GPU is ready, and on a Mac without one, the nodes are still there to be read.
        let scene = renderer?.simulation.scene ?? holder.scene
        let places = Dictionary((renderer?.simulation.targets.all ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let order = renderer == nil ? scene.readingOrder : scene.readingOrder.filter { places[$0] != nil }
        elements = elements.filter { order.contains($0.key) }
        return order.map { id in
            let element = element(id)
            element.setAccessibilityLabel(scene.summary(of: id))
            element.setAccessibilitySelected(renderer?.simulation.selected == id)
            element.setAccessibilityFocused(renderer?.simulation.selected == id)
            element.setAccessibilityFrameInParentSpace(places[id].map { target in
                let c = target.center * bounds.height, r = target.radius * bounds.height
                return NSRect(x: c.x - r, y: bounds.height - c.y - r, width: 2 * r, height: 2 * r)
            } ?? bounds)
            return element
        }
    }
}
