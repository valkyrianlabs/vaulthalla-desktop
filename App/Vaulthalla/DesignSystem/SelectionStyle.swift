import AppKit
import SwiftUI

extension View {
    /// The selected row of a native list or table in Vaulthalla's own colours: the selection token with a cyan marker at
    /// its leading edge, instead of the system's highlight. `value` is the selection, so the drawing follows it.
    func vaulthallaSelection<Value: Equatable>(_ value: Value) -> some View {
        background { SelectionPainter(value: value).accessibilityHidden(true) }
    }

    /// An inspector column on the panel colour, not the system's grey.
    func inspectorColumn(min: CGFloat = 300, ideal: CGFloat = 340, max: CGFloat = 460) -> some View {
        scrollContentBackground(.hidden)
            .background { Color.canvasRaised.ignoresSafeArea() }
            .inspectorColumnWidth(min: min, ideal: ideal, max: max)
    }
}

/// Finds the `NSTableView` SwiftUI put beside it, turns its own highlight off and draws the selection behind its rows.
/// SwiftUI has no say over either on macOS.
private struct SelectionPainter<Value: Equatable>: NSViewRepresentable {
    var value: Value

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) { probe.refreshSoon() }

    final class Probe: NSView {
        private weak var table: NSTableView?
        private var marks: [NSView] = []
        private var observers: [any NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detach() } else { refreshSoon() }
        }

        override func layout() {
            super.layout()
            refreshSoon()
        }

        /// After SwiftUI has applied the same update to the table.
        func refreshSoon() {
            Task { [weak self] in self?.refresh() }
        }

        private func refresh() {
            guard window != nil else { return }
            if table?.window !== window { attach() }
            guard let table else { return }
            // Row by row: `table.selectionHighlightStyle` makes the table build its rows anew, outside SwiftUI's update, and
            // a cell that reads the model from its environment then finds none and brings the app down.
            table.enumerateAvailableRowViews { row, _ in
                if row.selectionHighlightStyle != .none { row.selectionHighlightStyle = .none }
            }
            let rows = table.selectedRowIndexes.filter { $0 < table.numberOfRows }
            while marks.count > rows.count { marks.removeLast().removeFromSuperview() }
            while marks.count < rows.count { marks.append(Mark()) }
            for (mark, row) in zip(marks, rows) {
                // Below the rows, which draw no background of their own.
                if mark.superview !== table || table.subviews.first !== mark { table.addSubview(mark, positioned: .below, relativeTo: table.subviews.first) }
                let frame = table.rect(ofRow: row).insetBy(dx: table.effectiveStyle == .fullWidth ? 0 : 10, dy: 0)
                if mark.frame != frame { mark.frame = frame }
            }
        }

        private func attach() {
            detach()
            guard let found = nearestTable() else { return }
            table = found
            found.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            // A selected row that is scrolled in comes with the system's highlight.
            if let clip = found.enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
            }
            for name in [NSTableView.selectionDidChangeNotification, NSTableView.selectionIsChangingNotification,
                         NSView.frameDidChangeNotification, NSOutlineView.itemDidExpandNotification,
                         NSOutlineView.itemDidCollapseNotification] {
                observers.append(center.addObserver(forName: name, object: found, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
            }
        }

        private func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            marks.forEach { $0.removeFromSuperview() }
            marks = []
            table = nil
        }

        /// The table this view is the background of: the first one in the nearest ancestor that has any.
        private func nearestTable() -> NSTableView? {
            var ancestor = superview
            while let view = ancestor {
                let own = convert(bounds, to: nil)
                if let table = Self.tables(in: view).first(where: { $0.enclosingScrollView.map { $0.convert($0.bounds, to: nil).intersects(own) } ?? false }) {
                    return table
                }
                ancestor = view.superview
            }
            return nil
        }

        private static func tables(in view: NSView) -> [NSTableView] {
            view.subviews.flatMap { ($0 as? NSTableView).map { [$0] } ?? tables(in: $0) }
        }
    }

    private final class Mark: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
            setAccessibilityHidden(true)
        }

        required init?(coder: NSCoder) { nil }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            needsDisplay = true
        }

        override func draw(_ dirty: NSRect) {
            NSColor(Color.selection).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.radiusControl, yRadius: Theme.radiusControl).fill()
            NSColor(Color.accentFill).setFill()
            let height = min(bounds.height - 12, 18)
            NSBezierPath(roundedRect: NSRect(x: 0, y: (bounds.height - height) / 2, width: 3, height: height), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}
