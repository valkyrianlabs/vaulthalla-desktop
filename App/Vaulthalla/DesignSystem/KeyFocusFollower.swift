import AppKit
import SwiftUI

extension View {
    /// Tab onto a control below the fold scrolls it into view, as AppKit's own forms do. SwiftUI moves the focus there and
    /// leaves the page where it is, so the next press of Space would act on something nobody sees. And the ring keeps the width of
    /// a menu whose words change while it has the focus.
    func followsKeyFocus() -> some View {
        background { KeyFocusFollower().accessibilityHidden(true) }
    }
}

extension NSView {
    /// Scrolls every page around this view until `part` of it shows, with some room for the ring and for what stands beside it.
    func scrollPages(toShow part: NSRect) {
        var inside: NSView = self
        while let scroll = inside.enclosingScrollView {
            if let page = scroll.documentView {
                page.scrollToVisible(page.convert(part, from: self).insetBy(dx: 0, dy: -24))
            }
            inside = scroll
        }
    }
}

private extension NSView {
    /// The view in here that draws a focus ring at just this place in the window.
    func ring(at place: NSRect) -> NSView? {
        if !focusRingMaskBounds.isEmpty, convert(bounds, to: nil).insetBy(dx: -1, dy: -1).contains(place),
           abs(bounds.width - place.width) < 1, abs(bounds.height - place.height) < 1 { return self }
        return subviews.lazy.compactMap { $0.ring(at: place) }.first
    }
}

extension NSTableView {
    /// The selected row (the first ones, with nothing selected), in a page that scrolls around the table too: a table looks
    /// after its own scroll view only.
    func revealSelection() {
        guard numberOfRows > 0 else { return }
        let row = selectedRow >= 0 ? rect(ofRow: selectedRow) : rect(ofRow: 0).union(rect(ofRow: min(2, numberOfRows - 1)))
        var part = row
        part.origin.x = visibleRect.minX
        part.size.width = 1
        guard let outer = enclosingScrollView?.enclosingScrollView, outer.documentView !== self else { return }
        outer.documentView.map { _ = $0.scrollToVisible($0.convert(part, from: self).insetBy(dx: 0, dy: -24)) }
    }
}

private struct KeyFocusFollower: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) {}

    final class Probe: NSView {
        private var observation: NSKeyValueObservation?
        /// The ring of the control with the focus, while it is somewhere.
        private var ringMoves: (any NSObjectProtocol)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            followRing(in: nil)
            observation = window?.observe(\.firstResponder) { [weak self] window, _ in
                MainActor.assumeIsolated {
                    self?.followRing(in: window)
                    // A click's focus is where the pointer is already.
                    guard let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 48 else { return }
                    // Once the focus has settled and is laid out.
                    Task { [weak window] in
                        guard let window, let view = window.firstResponder as? NSView else { return }
                        Self.reveal(view)
                        self?.followRing(in: window)
                    }
                }
            }
        }

        /// SwiftUI draws the ring in a view of its own, right over its stand-in for the control. That view learns its new shape a
        /// moment after its new frame and doesn't draw again.
        private func followRing(in window: NSWindow?) {
            if let ringMoves { NotificationCenter.default.removeObserver(ringMoves) }
            ringMoves = nil
            guard let control = window?.firstResponder as? NSView, control.focusRingMaskBounds.isEmpty,
                  let ring = window?.contentView?.ring(at: control.convert(control.bounds, to: nil)) else { return }
            ringMoves = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: ring, queue: .main) { [weak ring] _ in
                Task { @MainActor in
                    for _ in 1...20 {
                        try? await Task.sleep(for: .milliseconds(100))
                        guard let ring, ring.focusRingMaskBounds.size != ring.bounds.size else { break }
                    }
                    ring?.noteFocusRingMaskChanged()
                }
            }
        }

        private static func reveal(_ view: NSView) {
            switch view {
            case is NSScroller: return
            case let table as NSTableView: table.revealSelection()
            default:
                // SwiftUI's stand-in for a focused control is as large as its page; only its ring tells where the control is.
                let ring = view.focusRingMaskBounds
                view.scrollPages(toShow: ring.isEmpty ? view.bounds : ring)
            }
        }
    }
}

/// Behind a row that draws its own focus ring, while it has the focus: brings the row into view when a key put it there.
struct FocusReveal: NSViewRepresentable {
    /// Without a key too.
    var always = false

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.always = always
        return probe
    }
    func updateNSView(_ probe: Probe, context: Context) {}

    final class Probe: NSView {
        var always = false
        private var isDone = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            guard !isDone, window != nil, !bounds.isEmpty else { return }
            isDone = true
            guard always || NSApp.currentEvent?.type == .keyDown else { return }
            Task { [weak self] in
                guard let self else { return }
                scrollPages(toShow: bounds)
            }
        }
    }
}
