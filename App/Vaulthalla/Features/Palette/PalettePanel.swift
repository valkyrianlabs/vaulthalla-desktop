import AppKit
import SwiftUI

/// The palette's own window over the main one. The main window's focus never moves: a selected row, a half-typed name and the text
/// cursor are where they were when this one goes. It is as large as the palette ever gets and clear around it, so a click beside the
/// palette lands on the shade, which closes it.
final class PalettePanel: NSPanel {
    /// Room for the shadow.
    static let margin: CGFloat = 56
    static let width: CGFloat = 640

    private unowned let controller: PaletteController
    private let shade = Shade()
    private var leaving: Task<Void, Never>?
    private var resizes: (any NSObjectProtocol)?

    init(controller: PaletteController) {
        self.controller = controller
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width + 2 * Self.margin, height: PaletteView.tallest + 2 * Self.margin),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)
        title = "Search and commands"
        setAccessibilitySubrole(.dialog)
        shade.onClick = { [weak controller] in controller?.close() }
        if let app = controller.app {
            contentView = NSHostingView(rootView: PaletteView(palette: controller).environment(app))
        }
        contentView?.layoutSubtreeIfNeeded()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// What a first showing costs beyond the next: the window server's window, the rows, the glyphs and the field's editor. Paid once
    /// where nobody sees it: clear, and behind `window`.
    func warm(under window: NSWindow) {
        guard !isVisible, window.isVisible, window.isOnActiveSpace, window.attachedSheet == nil else { return }
        place(over: window)
        (alphaValue, ignoresMouseEvents) = (0, true)
        order(.below, relativeTo: window.windowNumber)
        contentView?.layoutSubtreeIfNeeded()
        displayIfNeeded()
        if let field = contentView?.firstDescendant(PaletteTextField.self) {
            makeFirstResponder(field)
            makeFirstResponder(nil)
        }
        Task { [weak self] in
            guard let self, !controller.isOpen else { return }
            orderOut(nil)
            (alphaValue, ignoresMouseEvents) = (1, false)
        }
    }

    /// Over `window`, with the keyboard.
    func show(over window: NSWindow) {
        leaving?.cancel()
        (alphaValue, ignoresMouseEvents) = (1, false)
        place(over: window)
        if parent !== window {
            parent?.removeChildWindow(self)
            window.addChildWindow(self, ordered: .above)
            resizes = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated { if let window { self?.place(over: window) } }
            }
        }
        shade.cover(window)
        makeKeyAndOrderFront(nil)
        if let field = contentView?.firstDescendant(PaletteTextField.self) { makeFirstResponder(field) }
    }

    /// Gives the keyboard back now and goes once it has faded; opened again meanwhile, it turns round.
    func hide() {
        shade.uncover()
        if isKeyWindow { parent?.makeKey() }
        leaving?.cancel()
        leaving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Motion.Duration.quick.rawValue + 0.03))
            guard !Task.isCancelled, let self else { return }
            parent?.removeChildWindow(self)
            resizes.map(NotificationCenter.default.removeObserver)
            resizes = nil
            orderOut(nil)
        }
    }

    private func place(over window: NSWindow) {
        let over = window.frame
        // An eighth down, and never further than the whole of it has room for.
        let down = max(28, min(over.height * 0.12, over.height - PaletteView.tallest - 24))
        shade.lie(over: window)
        setFrameOrigin(NSPoint(x: (over.midX - frame.width / 2).rounded(), y: (over.maxY - down - frame.height + Self.margin).rounded()))
    }

    /// Another of the app's windows has the keyboard now. While another app has it, the palette waits.
    override func resignKey() {
        super.resignKey()
        Task { [weak self] in
            guard let self, NSApp.isActive, !isKeyWindow else { return }
            controller.close()
        }
    }

    override func cancelOperation(_ sender: Any?) { controller.close() }
    override func performClose(_ sender: Any?) { controller.close() }
    override func close() { controller.close() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let keys = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // Return and Enter.
        if event.type == .keyDown, keys == .command, [36, 76].contains(event.keyCode) {
            controller.choose(second: true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// What dims the window behind the palette and takes the clicks meant for none of it. A layer, not a view: after a view was put into
    /// a window's frame, clear or hidden or not, the page shows through behind the window's title for as long as the window lives.
    private final class Shade {
        var onClick: () -> Void = {}
        private let layer = CALayer()
        private var monitor: Any?

        init() {
            layer.backgroundColor = NSColor(Color.canvas).withAlphaComponent(0.6).cgColor
            layer.opacity = 0
            // Above the toolbar too.
            layer.zPosition = 10_000
        }

        func cover(_ window: NSWindow) {
            guard let frame = window.contentView?.superview?.layer else { return }
            if layer.superlayer !== frame { frame.addSublayer(layer) }
            lie(over: window)
            fade(to: 1, .quick, .enter)
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self, weak window] event in
                    guard let self, let window, event.window === window else { return event }
                    if event.type != .scrollWheel { onClick() }
                    return nil
                }
            }
        }

        func lie(over window: NSWindow) {
            guard let bounds = window.contentView?.superview?.bounds, layer.frame != bounds else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = bounds
            CATransaction.commit()
        }

        /// Nothing in the way once it is going.
        func uncover() {
            monitor.map(NSEvent.removeMonitor)
            monitor = nil
            fade(to: 0, .quick, .exit)
        }

        private func fade(to opacity: Float, _ duration: Motion.Duration, _ curve: Motion.Curve) {
            Motion.animateFade(duration, curve) {
                CATransaction.setAnimationDuration(NSAnimationContext.current.duration)
                CATransaction.setAnimationTimingFunction(NSAnimationContext.current.timingFunction)
                layer.opacity = opacity
            }
        }
    }
}

extension NSView {
    fileprivate func firstDescendant<View: NSView>(_ type: View.Type) -> View? {
        for view in subviews {
            if let found = view as? View ?? view.firstDescendant(type) { return found }
        }
        return nil
    }
}

final class PaletteTextField: NSTextField {
    /// Typing goes here as soon as it shows.
    var takesKeys = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard takesKeys, window != nil else { return }
        Task { [weak self] in _ = self?.window?.makeFirstResponder(self) }
    }
}

/// The palette's field. AppKit's own, because its editor says which keys it doesn't need itself: the arrows up and down, Return and
/// Escape, never while an input method is composing. Everything else a text field does, it does.
struct PaletteField: NSViewRepresentable {
    @Binding var text: String
    var prompt: String
    var move: (Int) -> Void
    var choose: () -> Void
    var cancel: () -> Void
    var label = "Search and commands"
    var size: CGFloat = 17
    var takesKeys = false
    /// Left (-1) and right (1) while nothing is typed; false: the field's own.
    var across: (Int) -> Bool = { _ in false }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> PaletteTextField {
        let field = PaletteTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: size)
        field.textColor = NSColor(Color.fg)
        field.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [
            .foregroundColor: NSColor(Color.fgFaint), .font: NSFont.systemFont(ofSize: size),
        ])
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.isAutomaticTextCompletionEnabled = false
        field.setAccessibilityLabel(label)
        field.takesKeys = takesKeys
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: PaletteTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteField

        init(_ parent: PaletteField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.moveDown), #selector(NSResponder.insertTab): parent.move(1)
            case #selector(NSResponder.moveUp), #selector(NSResponder.insertBacktab): parent.move(-1)
            case #selector(NSResponder.moveLeft): return parent.text.isEmpty && parent.across(-1)
            case #selector(NSResponder.moveRight): return parent.text.isEmpty && parent.across(1)
            case #selector(NSResponder.scrollPageDown), #selector(NSResponder.pageDown): parent.move(8)
            case #selector(NSResponder.scrollPageUp), #selector(NSResponder.pageUp): parent.move(-8)
            case #selector(NSResponder.insertNewline): parent.choose()
            case #selector(NSResponder.cancelOperation): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
