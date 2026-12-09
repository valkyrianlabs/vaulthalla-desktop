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
        frame(minHeight: minHeight, maxHeight: .infinity, alignment: .top)
            .clipped()
    }
}
