import AppKit
import SwiftUI

extension Theme {
    /// The least a page's table keeps when the window is short: its header and about three rows.
    static let tableMinHeight: CGFloat = 120
}

extension View {
    /// For a page's table (or list) below fixed content: it takes the height that is left and scrolls its own rows, and
    /// it never decides how tall the page must be.
    ///
    /// A flexible frame given both bounds sizes itself from the height its parent offers, clamped to those bounds,
    /// without asking the view inside. So the table adds exactly `minHeight` to the page's minimum, whatever the system
    /// table reports, and anything it draws past its space is clipped. The blank window of issue #156 was not the
    /// table: it was only stretched by the page's minimum height, which a fixed-size text set (`fillsDetailColumn`).
    func fillsRemainingHeight(minHeight: CGFloat = Theme.tableMinHeight) -> some View {
        frame(minHeight: minHeight, idealHeight: minHeight, maxHeight: .infinity, alignment: .top)
            .clipped()
    }

    /// For a table in a ``FillingPage``: it is as tall as all its rows, so the page is the one thing that scrolls.
    func showsEveryRow(of rows: Int) -> some View { modifier(EveryRow(rows: rows)) }
}

private struct EveryRow: ViewModifier {
    var rows: Int
    /// What the table measures once it has laid its rows out; an estimate until then, and after rows come or go.
    @State private var measured: (rows: Int, height: CGFloat)?

    func body(content: Content) -> some View {
        content
            .background {
                TableHeightProbe(rows: rows) { height in
                    if measured?.rows != rows || measured?.height != height { measured = (rows, height) }
                }
                .accessibilityHidden(true)
            }
            .fillsRemainingHeight(minHeight: max(height, Theme.tableMinHeight))
    }

    private var height: CGFloat {
        if let measured, measured.rows == rows { return measured.height }
        return 46 + 46 * CGFloat(rows)
    }
}

/// The height the `NSTableView` beside it needs to show every row, its header included. SwiftUI's `Table` doesn't tell.
private struct TableHeightProbe: NSViewRepresentable {
    var rows: Int
    var changed: (CGFloat) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ probe: Probe, context: Context) {
        (probe.rows, probe.changed) = (rows, changed)
        probe.measureSoon()
    }

    final class Probe: NSView {
        var rows = 0
        var changed: ((CGFloat) -> Void)?
        private weak var table: NSTableView?
        private var observer: (any NSObjectProtocol)?
        private var clipObserver: (any NSObjectProtocol)?
        private var selection: (any NSObjectProtocol)?
        private var below: CGFloat = 0
        /// Where the rows ended when their heights were last taken anew.
        private var settledEnd: CGFloat = 0
        private var settling: Task<Void, Never>?
        private var isDue = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { return measureSoon() }
            detach()
        }

        override func layout() {
            super.layout()
            measureSoon()
        }

        /// After the layout that is under way, and once for all that it moves.
        func measureSoon() {
            guard !isDue else { return }
            isDue = true
            Task { [weak self] in
                self?.isDue = false
                self?.measure()
            }
        }

        private func measure() {
            guard window != nil else { return }
            if table?.window !== window { attach() }
            guard let table, let scroll = table.enclosingScrollView, rows > 0, table.numberOfRows == rows else { return }
            // Nothing in it to scroll up and down, so the wheel moves the page.
            if scroll.verticalScrollElasticity != .none { scroll.verticalScrollElasticity = .none }
            clearHeader(of: scroll)
            // The header lies over the clip view's upper edge, and a scroll bar that always shows over its lower one.
            let clip = scroll.contentView
            let covered = clip.contentInsets.top + clip.contentInsets.bottom + scroll.bounds.height - clip.frame.height
            // The same room below the last row as above the first, or what the table turned out to keep there.
            let rowsEnd = table.rect(ofRow: rows - 1).maxY
            below = max(below, table.rect(ofRow: 0).minY)
            if table.frame.height + covered > scroll.bounds.height + 0.5 {
                // Bounded: while rows come and go the table's own height lags behind them.
                below = max(below, min(table.frame.height - rowsEnd, 24))
            }
            changed?((rowsEnd + below + covered).rounded(.up))
            if abs(rowsEnd - settledEnd) > 0.5 { settleSoon(table) }
        }

        /// Rows of several lines that come into view in one jump, while the table still grows, can keep the height another row had:
        /// too short for their words, or with a gap below. Once the table rests, it measures them anew if one of them doesn't fit.
        private func settleSoon(_ table: NSTableView) {
            settling?.cancel()
            settling = Task { [weak self, weak table] in
                guard (try? await Task.sleep(for: .milliseconds(120))) != nil, let self, let table, table.numberOfRows == rows else { return }
                if hasMisfits(table) {
                    // Nothing less makes AppKit forget a height it has measured: not `noteHeightOfRows`, nor a new layout.
                    table.usesAutomaticRowHeights = false
                    table.usesAutomaticRowHeights = true
                    table.layoutSubtreeIfNeeded()
                }
                settledEnd = table.rect(ofRow: rows - 1).maxY
                measureSoon()
            }
        }

        /// Whether a row in view is not as tall as its tallest cell.
        private func hasMisfits(_ table: NSTableView) -> Bool {
            guard table.usesAutomaticRowHeights else { return false }
            var found = false
            table.enumerateAvailableRowViews { view, _ in
                let needed = (0..<view.numberOfColumns).compactMap { (view.view(atColumn: $0) as? NSView)?.fittingSize.height }.max() ?? 0
                if needed > 0, abs(view.frame.height - needed) > 1 { found = true }
            }
            return found
        }

        /// On some pages AppKit lays a grey band behind the header, for rows to slide under. These never do, and the header has the
        /// page behind it as every other table's has.
        private func clearHeader(of scroll: NSScrollView) {
            scroll.drawsBackground = false
            for view in scroll.subviews where !(view is NSScroller) {
                if let clip = view as? NSClipView {
                    clip.drawsBackground = false
                    if clip !== scroll.contentView { clearBands(in: clip) }
                } else {
                    view.alphaValue = 0
                }
            }
        }

        private func clearBands(in view: NSView) {
            for below in view.subviews where !(below is NSTableHeaderView) {
                let name = String(describing: type(of: below))
                if name.contains("Pocket") || name.contains("Backdrop") { below.alphaValue = 0 } else { clearBands(in: below) }
            }
        }

        private func attach() {
            detach()
            guard let found = nearestTable() else { return }
            table = found
            found.postsFrameChangedNotifications = true
            observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: found, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.measureSoon() }
            }
            // A scroll bar that comes or goes changes only the clip view.
            if let clip = found.enclosingScrollView?.contentView {
                clip.postsFrameChangedNotifications = true
                clipObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.measureSoon() }
                }
            }
            // The page follows the arrow keys, as the table's own scroll view would.
            let name = found is NSOutlineView ? NSOutlineView.selectionDidChangeNotification : NSTableView.selectionDidChangeNotification
            selection = NotificationCenter.default.addObserver(forName: name, object: found, queue: .main) { [weak found] _ in
                MainActor.assumeIsolated {
                    if NSApp.currentEvent?.type == .keyDown { found?.revealSelection() }
                }
            }
        }

        private func detach() {
            [observer, clipObserver, selection].forEach { $0.map(NotificationCenter.default.removeObserver) }
            settling?.cancel()
            (observer, clipObserver, selection, table, below, settledEnd) = (nil, nil, nil, nil, 0, 0)
        }
    }
}

extension NSView {
    /// The table this view is the background of: the first one in the nearest ancestor that has any.
    func nearestTable() -> NSTableView? {
        func tables(in view: NSView) -> [NSTableView] {
            view.subviews.flatMap { ($0 as? NSTableView).map { [$0] } ?? tables(in: $0) }
        }
        let own = convert(bounds, to: nil)
        var ancestor = superview
        while let view = ancestor {
            if let table = tables(in: view).first(where: { $0.enclosingScrollView.map { $0.convert($0.bounds, to: nil).intersects(own) } ?? false }) {
                return table
            }
            ancestor = view.superview
        }
        return nil
    }
}

/// A page of fixed panels with a table that takes what height is left (``SwiftUICore/View/fillsRemainingHeight(minHeight:)``).
/// Where the window is too short for the panels and the table's least height, the page scrolls instead of squeezing the
/// table away.
struct FillingPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                FillHeight(height: proxy.size.height) {
                    VStack(alignment: .leading, spacing: 0) { content }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollContentBackground(.hidden)
        }
    }

    /// As tall as the window, or as its content needs.
    private struct FillHeight: Layout {
        var height: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let page = subviews.first else { return .zero }
            let needed = page.sizeThatFits(.init(width: proposal.width, height: nil))
            return CGSize(width: proposal.width ?? needed.width, height: max(height, needed.height))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
        }
    }
}
