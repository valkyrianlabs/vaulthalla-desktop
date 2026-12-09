import AppKit
import SwiftUI
import Testing
@testable import VHPageLayout

/// The window's minimum size is its content's size for a zero proposal (`windowResizability(.contentMinSize)`; the split
/// view asks each column the same), so these lay pages out with SwiftUI exactly that way. No window, no app.
@MainActor
@Suite struct PageHeightTests {
    /// A page that doesn't scroll, like a node's Devices page: fixed-size prose above a table that takes the rest.
    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("A key is made in this Mac's Secure Enclave and you approve it once in vh-storage's web console; after "
                 + "that, approvals here ask for Touch ID, your Apple Watch or your Mac's password.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Color.clear
        }
    }

    private func size(of view: some View, for proposal: CGSize) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: proposal)
    }

    /// Worth: the blank window of issue #156 coming back. A page's text decided the window's minimum height (one
    /// character per line at zero width, about 1,900 pt here), the window's content was laid out far taller than the
    /// window and only an empty slice showed.
    @Test func aPageNeverSetsTheWindowsMinimumHeight() {
        // What the window got before: the mechanism is still there for an unguarded page.
        #expect(size(of: page, for: .zero).height > 1000)
        #expect(size(of: page.fillsDetailColumn(), for: .zero).height == 0)
    }

    /// Worth: a guard that bounds the minimum by shrinking pages to their content, leaving part of the window empty.
    @Test func thePageStillFillsTheColumn() {
        let column = CGSize(width: 1300, height: 1000)
        #expect(size(of: page.fillsDetailColumn(), for: column) == column)
    }
}
