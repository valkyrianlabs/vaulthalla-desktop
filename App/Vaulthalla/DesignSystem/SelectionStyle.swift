import AppKit
import SwiftUI

extension View {
    /// The selected row of a native list or table in Vaulthalla's own colours: the selection token with a cyan marker at
    /// its leading edge, instead of the system's highlight. `value` is the selection, so the drawing follows it. `slides`: the mark
    /// of a single selection moves to the next row, and the list shows it. `isCursor`: the keys stand there and nothing is opened yet: an outline.
    func vaulthallaSelection<Value: Equatable>(_ value: Value, slides: Bool = false, isCursor: Bool = false) -> some View {
        background { SelectionPainter(value: value, slides: slides, isCursor: isCursor).accessibilityHidden(true) }
    }

    /// An inspector column on the panel colour, not the system's grey.
    func inspectorColumn(min: CGFloat = 300, ideal: CGFloat = 340, max: CGFloat = 460) -> some View {
        scrollContentBackground(.hidden)
            // Something short (an error, a spinner) still has the whole column behind it.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { Color.canvasRaised.ignoresSafeArea() }
            .inspectorColumnWidth(min: min, ideal: ideal, max: max)
    }

    /// A sheet on the panel colour, not the system's material, which takes its tint from the desktop picture, and never
    /// taller than its window.
    func vaulthallaSheet(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                         @ViewBuilder content: @escaping () -> some View) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            SheetRoom { content() }.presentationBackground { SheetSurface() }
        }
    }

    /// ``vaulthallaSheet(isPresented:onDismiss:content:)`` for one item.
    func vaulthallaSheet<Item: Identifiable>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
                                             @ViewBuilder content: @escaping (Item) -> some View) -> some View {
        sheet(item: item, onDismiss: onDismiss) { item in
            SheetRoom { content(item) }.presentationBackground { SheetSurface() }
        }
    }

    /// A table that is the page: its text starts where the page's title does, not at the sidebar's edge.
    func pageTable() -> some View { padding(.leading, Theme.pagePadding - 18) }
}

/// One step above the panels: a sheet has to read as its own window over a page in the same navy.
private struct SheetSurface: View {
    var body: some View { Color.canvasRaised.overlay(Color.surface2) }
}

/// Shows or hides the inspector beside a table. It opens with what is selected: an empty one only takes the table's room.
struct InspectorButton: View {
    @Binding var isShown: Bool
    var hasSubject: Bool

    var body: some View {
        Button("Inspector", systemImage: "sidebar.trailing") { isShown.toggle() }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(!hasSubject)
            .help(isShown && hasSubject ? "Hide the inspector (⌥⌘I)" : "Show the inspector (⌥⌘I)")
    }
}

/// In a list's row: takes the system's highlight off as the row is laid out for the first time. Without an animation, as under Reduce
/// Motion, a list builds its new rows while they are laid out to be drawn, after ``vaulthallaSelection(_:slides:isCursor:)`` had its
/// turn, and the selected one was bright for a frame or two.
struct QuietRow: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) { probe.needsLayout = true }

    final class Probe: NSView {
        override var wantsUpdateLayer: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (needsLayout, needsDisplay) = (true, true)
        }

        override func layout() {
            super.layout()
            quiet()
        }

        override func updateLayer() { quiet() }

        private func quiet() {
            var view = superview
            while let next = view, !(next is NSTableRowView) { view = next.superview }
            (view as? NSTableRowView)?.quiet()
        }
    }
}

extension NSTableRowView {
    /// Without the system's highlight.
    fileprivate func quiet() {
        if selectionHighlightStyle != .none { selectionHighlightStyle = .none }
        // A row that was selected when it was built keeps the highlight it was built with.
        for highlight in subviews where highlight is NSVisualEffectView && !highlight.isHidden { highlight.isHidden = true }
    }
}

/// Finds the `NSTableView` SwiftUI put beside it, turns its own highlight off, draws the selection behind its
/// rows and fits its columns to its width. SwiftUI has no say over any of that on macOS.
private struct SelectionPainter<Value: Equatable>: NSViewRepresentable {
    var value: Value
    /// Never the same: the rows can change under a selection that doesn't (a filter takes the selected one away), and its mark
    /// must not stay behind.
    private let drawn = UUID()

    var slides: Bool
    var isCursor: Bool

    init(value: Value, slides: Bool, isCursor: Bool) { (self.value, self.slides, self.isCursor) = (value, slides, isCursor) }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) {
        (probe.slides, probe.isCursor) = (slides, isCursor)
        probe.refreshSoon()
    }

    final class Probe: NSView {
        private weak var table: NSTableView?
        private var columns = ColumnFit()
        private var marks: [Mark] = []
        var slides = false, isCursor = false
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
            Task { [weak self] in
                self?.refresh()
                self?.straighten()
            }
        }

        private var watch: CFRunLoopObserver?

        /// Rows that fold and unfold are built some time after the update, each with the system's highlight: it is taken off
        /// before it is drawn, for as long as the list shows. Off every row: one can be lit before the table calls it selected.
        func watchRows() {
            guard watch == nil, window != nil else { return }
            // Just ahead of Core Animation's own, which draws.
            watch = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_999_000) { [weak self] observer, _ in
                MainActor.assumeIsolated {
                    guard let self, self.window != nil else { return CFRunLoopObserverInvalidate(observer) }
                    self.quiet()
                }
            }
            if let watch { CFRunLoopAddObserver(CFRunLoopGetMain(), watch, .commonModes) }
        }

        // Row by row: `table.selectionHighlightStyle` makes the table build its rows anew, outside SwiftUI's update, and
        // a cell that reads the model from its environment then finds none and brings the app down.
        private func quiet() {
            table?.enumerateAvailableRowViews { row, _ in row.quiet() }
        }

        /// A table that scrolls to a row selected before it showed puts that row's inset edge at its own: every column
        /// stands that far left of its page until something scrolls it back.
        private func straighten() {
            guard let table, let scroll = table.enclosingScrollView else { return }
            let clip = scroll.contentView
            guard clip.bounds.minX > 0, clip.bounds.minX <= 10 else { return }
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY))
            scroll.reflectScrolledClipView(clip)
        }

        private func refresh() {
            guard window != nil else { return }
            if table?.window !== window { attach() }
            guard let table else { return }
            columns.fit(table)
            quiet()
            let rows = table.selectedRowIndexes.filter { $0 < table.numberOfRows }
            while marks.count > rows.count { marks.removeLast().removeFromSuperview() }
            while marks.count < rows.count { marks.append(Mark()) }
            for (mark, row) in zip(marks, rows) {
                // Below the rows, which draw no background of their own.
                if mark.superview !== table || table.subviews.first !== mark { table.addSubview(mark, positioned: .below, relativeTo: table.subviews.first) }
                let frame = table.rect(ofRow: row).insetBy(dx: table.effectiveStyle == .fullWidth ? 0 : 10, dy: 0)
                if mark.isCursor != isCursor { mark.isCursor = isCursor }
                // What it was last sent to: on its way there its own frame says otherwise.
                guard mark.place != frame else { continue }
                let isFirst = mark.place == nil
                mark.place = frame
                if slides, !isFirst, rows.count == 1, !Motion.isStill {
                    Motion.animateMove(.base, .snap) { mark.animator().frame = frame }
                } else {
                    mark.frame = frame
                }
                if slides { table.scrollRowToVisible(row) }
            }
        }

        private func attach() {
            detach()
            guard let found = nearestTable() else { return }
            table = found
            if slides { watchRows() }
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
            if let watch { CFRunLoopObserverInvalidate(watch) }
            watch = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            marks.forEach { $0.removeFromSuperview() }
            marks = []
            columns = ColumnFit()
            table = nil
        }
    }

    private final class Mark: NSView {
        var place: NSRect?
        var isCursor = false { didSet { needsDisplay = true } }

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
            if isCursor {
                NSColor(Color.accentLine).setStroke()
                let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: Theme.radiusControl, yRadius: Theme.radiusControl)
                edge.lineWidth = 2
                return edge.stroke()
            }
            NSColor(Color.selection).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.radiusControl, yRadius: Theme.radiusControl).fill()
            NSColor(Color.accentFill).setFill()
            let height = min(bounds.height - 12, 18)
            NSBezierPath(roundedRect: NSRect(x: 0, y: (bounds.height - height) / 2, width: 3, height: height), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}
