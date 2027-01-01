import SwiftUI
import VHCore
import VHFlow
import VHHome

/// The picture behind a server's pages: its own light, calm while it is well, and its state and traffic as Home's map has
/// them. A view of its own, so a new rate redraws the picture and not the page.
struct NodeArt: View {
    var node: Node
    var scroll: ArtScroll?

    @Environment(AppModel.self) private var model

    var body: some View {
        let server = model.homeServer(node)
        ArtBackdrop(plate: .midnightGate, tint: HeaderArt.Tint(nodeID: node.serverNodeID ?? node.id.rawValue),
                    state: HomeRealm.state(of: server.server), bytesPerSecond: HomeRealm.bytesPerSecond(of: server), scroll: scroll)
    }
}
