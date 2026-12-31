import AppKit

/// The realm's own view: pointer, trackpad, keys and VoiceOver, turned into calls on the simulation. The rules are in
/// ``FlowSimulation`` and ``FlowTargets``, tested without a view.
@MainActor
final class FlowCanvas: MetalCanvas {
    @MainActor private final class Holder { var renderer: FlowRenderer?, scene = FlowScene() }

    var zoomsOnScroll = true
    var onSelect: ((FlowNode.ID?) -> Void)?
    var onOpen: ((FlowNode.ID) -> Void)?

    private let holder: Holder
    private var renderer: FlowRenderer? { holder.renderer }
    private var reported: FlowNode.ID?
    private var dragged = false
    private var elements: [FlowNode.ID: NodeElement] = [:]

    init() {
        let holder = Holder()
        self.holder = holder
        super.init(mayBeBright: true) { gpu in
            let renderer = FlowRenderer(gpu: gpu)
            renderer.show(holder.scene)
            holder.renderer = renderer
            return renderer
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Servers, vaults and transfers")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    func show(_ scene: FlowScene) {
        guard scene != holder.scene else { return }
        let nodes = holder.scene.nodes.map(\.id)
        holder.scene = scene
        renderer?.show(scene)
        changed()
        if nodes != scene.nodes.map(\.id) { NSAccessibility.post(element: self, notification: .layoutChanged) }
    }

    /// Draws what changed, and tells the host when the selection did: later, because this may run inside its own update.
    private func changed() {
        contentChanged()
        let selected = renderer?.simulation.selected
        guard selected != reported else { return }
        reported = selected
        if let selected { NSAccessibility.post(element: element(selected), notification: .focusedUIElementChanged) }
        Task { [weak self] in self?.onSelect?(selected) }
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

    /// Flies to a server, or back when it is already there; anything else is the host's to open.
    private func open(_ id: FlowNode.ID) {
        guard let renderer, let node = holder.scene.nodes.first(where: { $0.id == id }) else { return }
        if FlowSimulation.canFocus(node.kind) {
            renderer.focus(on: renderer.simulation.focus == id ? nil : id)
        } else {
            onOpen?(id)
        }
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
