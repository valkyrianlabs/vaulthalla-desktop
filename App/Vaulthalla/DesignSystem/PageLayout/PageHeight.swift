import SwiftUI

extension View {
    /// The detail column's page: it fills the column, and it never decides how tall the window must be (issue #156).
    ///
    /// The window takes its minimum size from its content (`windowResizability(.contentMinSize)`), and the split view
    /// asks each column for its minimum by laying it out with a zero proposal: zero width as well as zero height. At
    /// zero width a text that is fixed-size vertically breaks after every character. On a node's Devices page, which
    /// does not scroll, the "Set Up Approvals on This Mac…" explanation (and likewise "Allow Apple Watch Too…") did
    /// that, so the column claimed about 2,400 pt: the window's content was laid out 2488 pt tall in a 1000 pt window,
    /// centered, and only an empty stretch of the device table showed, under a sidebar pushed off the top. 91 pt of
    /// that, seven characters at 13 pt, is the difference between a server's name of ten letters and one of three, as
    /// measured on both.
    ///
    /// A flexible frame given both height bounds sizes itself from the height it is offered, without asking the page,
    /// so no page can set the window's minimum height, whatever its text does. The page is laid out at the column's
    /// real width and height; one taller than a short window loses its bottom, never its header.
    func fillsDetailColumn() -> some View {
        frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
    }
}
