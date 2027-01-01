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

    @Environment(AppModel.self) private var model

    var body: some View {
        let server = model.homeServer(node)
        ArtBackdrop(plate: .midnightGate, tint: HeaderArt.Tint(nodeID: node.serverNodeID ?? node.id.rawValue),
                    state: isLit ? HomeRealm.state(of: server.server) : .offline,
                    bytesPerSecond: isLit ? HomeRealm.bytesPerSecond(of: server) : 0, scroll: scroll)
    }
}
