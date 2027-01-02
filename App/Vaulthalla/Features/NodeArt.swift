import SwiftUI
import VHCore
import VHFlow
import VHHome

/// The picture behind a server's pages: its own light, calm while it is well, and its state and traffic as Home's map has
/// them. A view of its own, so a new rate redraws the picture and not the page.
struct NodeArt: View {
    var node: Node
    var scroll: ArtScroll?
    /// Off while nothing is known of the server now: the picture is grey and still, whatever the map last knew.
    var isLit = true
    /// Whether what the page shows is what the server says now.
    var isReachable = true

    @Environment(AppModel.self) private var model
    @State private var returns = ServerReturns()

    var body: some View {
        let server = model.homeServer(node)
        // As the switcher and the page's badge say it; the map gives a server that just went a moment more.
        let isLit = isLit && isReachable && model.status(for: node) == .online
        ArtBackdrop(plate: .midnightGate, tint: HeaderArt.Tint(nodeID: node.serverNodeID ?? node.id.rawValue),
                    state: isLit ? HomeRealm.state(of: server.server) : .offline,
                    bytesPerSecond: isLit ? HomeRealm.bytesPerSecond(of: server) : 0, returns: returns.count, scroll: scroll)
            .onChange(of: isHere, initial: true) { returns.look(isHere: isHere) }
    }

    /// nil: it is being connected to, or its first answers are on their way.
    private var isHere: Bool? {
        switch model.status(for: node) {
        case .online where isReachable: isLit ? true : nil
        case .online, .revoked: false
        // Before the first connection of this run nobody knows.
        case .offline: model.offlineReason(for: node.id) == nil ? nil : false
        case .connecting, .notPaired: nil
        }
    }
}
