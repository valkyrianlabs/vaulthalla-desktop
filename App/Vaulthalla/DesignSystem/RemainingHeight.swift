import SwiftUI

extension Theme {
    /// The least a page's table keeps when the window is short: its header and about three rows.
    static let tableMinHeight: CGFloat = 120
}

extension View {
    /// For a page's table (or list) below fixed content: it takes the height that is left and scrolls its own rows, and
    /// it never decides how tall the page must be (issue #156).
    ///
    /// A flexible frame given both bounds sizes itself from the height its parent offers, clamped to those bounds,
    /// without asking the view inside. So the page's minimum height is its fixed content plus `minHeight`, whatever
    /// the system table reports. That report is what blanked the window: on a node's Devices page, after the app had
    /// been up a while, the table claimed about 1800 pt of minimum height for one row, the page passed it up, and
    /// the window's content was laid out 2488 pt tall in a 1000 pt window, centered, so only an empty slice showed.
    /// With this frame such a table only overflows the space it was given, and the overflow is clipped.
    func fillsRemainingHeight(minHeight: CGFloat = Theme.tableMinHeight) -> some View {
        frame(minHeight: minHeight, maxHeight: .infinity, alignment: .top)
            .clipped()
    }
}
