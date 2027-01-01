import SwiftUI

extension Theme {
    /// The least a page's table keeps when the window is short: its header and about three rows.
    static let tableMinHeight: CGFloat = 120

    /// In a ``FillingPage``: all of a short table, and enough of a long one to scroll in.
    static func tableHeight(rows: Int) -> CGFloat { 46 + 46 * CGFloat(min(max(rows, 2), 6)) }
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
