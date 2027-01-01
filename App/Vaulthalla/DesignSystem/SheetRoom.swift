import AppKit
import SwiftUI

/// No sheet is taller than its window: it gets what it asks for as long as that fits below the toolbar, and what fits
/// otherwise. What gives way is the sheet's own scrolling part (``SheetScroll``, a `Form`, a `List`), so its title and its
/// buttons stay in reach.
struct SheetRoom<Content: View>: View {
    @ViewBuilder var content: Content

    @State private var height = WindowProbe.room(around: nil)

    var body: some View {
        HeightCap(height: height) { content }
            .background { WindowProbe { height = $0 } }
            .followsKeyFocus()
    }

    /// The height a sheet may take in the window under it, also when it is a sheet over a sheet.
    private struct WindowProbe: NSViewRepresentable {
        var changed: (CGFloat) -> Void

        /// Kept free between a full-height sheet and the window's lower edge.
        private static var margin: CGFloat { 16 }

        /// `sheet` is nil before there is a window: then the one the person is looking at counts.
        static func room(around sheet: NSWindow?) -> CGFloat {
            bottom(of: sheet).map { $0.contentLayoutRect.height - margin } ?? .infinity
        }

        private static func bottom(of sheet: NSWindow?) -> NSWindow? {
            guard var window = sheet?.sheetParent ?? NSApp.keyWindow ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return nil }
            while let parent = window.sheetParent { window = parent }
            return window
        }

        func makeNSView(context: Context) -> Probe { Probe() }
        func updateNSView(_ probe: Probe, context: Context) { probe.changed = changed }

        final class Probe: NSView {
            var changed: ((CGFloat) -> Void)?
            private var observer: (any NSObjectProtocol)?

            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                observer.map(NotificationCenter.default.removeObserver)
                observer = nil
                // The sheet hangs on its parent only once this update is over.
                if window != nil { Task { [weak self] in self?.attach() } }
            }

            private func attach() {
                guard let sheet = window, let parent = WindowProbe.bottom(of: sheet), parent !== sheet else { return }
                changed?(WindowProbe.room(around: sheet))
                observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: parent, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.changed?(WindowProbe.room(around: self?.window)) }
                }
            }
        }
    }
}

/// What is in it gets the height it asks for, up to this one.
struct HeightCap: Layout {
    var height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let wanted = content.sizeThatFits(proposal)
        guard wanted.height > height else { return wanted }
        return content.sizeThatFits(.init(width: wanted.width, height: height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

/// The part of a sheet that scrolls once the sheet has no room for all of it. It is as tall as what is in it, so a short
/// sheet stays short.
struct SheetScroll<Content: View>: View {
    var spacing: CGFloat = 14
    var maxHeight: CGFloat = .infinity
    /// Goes back to the top when it changes: what is said there is new.
    var top = 0
    @ViewBuilder var content: Content

    @State private var position = ScrollPosition()
    /// Room for the focus ring of a field at the edge, which the scroll view would cut off.
    private static var ring: CGFloat { 4 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Self.ring)
        }
        .scrollPosition($position)
        .scrollBounceBehavior(.basedOnSize)
        .onChange(of: top) { position.scrollTo(edge: .top) }
        .frame(maxHeight: maxHeight)
        .padding(-Self.ring)
    }
}

extension View {
    /// A sheet of this size, or as tall as its window has room for (``SheetRoom``).
    func sheetFrame(width: CGFloat, height: CGFloat) -> some View {
        frame(width: width).frame(minHeight: min(height, 320), idealHeight: height, maxHeight: height)
    }
}
