import SwiftUI
import VHContract
import VHCore
import VHNodes

extension View {
    /// Opens a new server's setup guide by itself, once, whichever of its pages shows first. The server remembers that
    /// somebody has seen it; one that was in use before the guide existed only has it on its Overview.
    func offersSetupGuide(for node: Node) -> some View { modifier(SetupGuideOpener(node: node)) }
}

private struct SetupGuideOpener: ViewModifier {
    var node: Node
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.background {
            if let queries = model.liveQueries(for: node), queries.supports(capability: .setupGuide) == .yes {
                SetupGuideWatcher(node: node, queries: queries)
            }
        }
    }
}

/// Asks once per connection. An account that isn't a super admin is refused, which means: nothing to show.
private struct SetupGuideWatcher: View {
    var node: Node
    var queries: NodeQueries
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let state = queries.query(Ws.Setup.Guide.State.self)
        Color.clear
            .observing(state)
            .onChange(of: state.value?.status, initial: true) { _, status in
                if let status, SetupGuideOffer(status: status) == .open, model.sheet == nil { model.setupGuideNode = node.id }
            }
            .vaulthallaSheet(isPresented: Binding(get: { model.setupGuideNode == node.id },
                                        set: { if !$0 { model.setupGuideNode = nil } })) {
                SetupGuideSheet(node: node, queries: queries)
            }
    }
}

/// The guide on the Overview: what is still open, and the way back in; at the top until it is finished or sent away. Not
/// there for accounts the server refuses it to.
struct SetupGuidePanel: View {
    var node: Node
    var queries: NodeQueries
    /// The place on the page this one is for.
    var place: SetupGuideOffer
    @Environment(AppModel.self) private var model

    var body: some View {
        if queries.supports(capability: .setupGuide) == .yes,
           let guide = queries.query(Ws.Setup.Guide.Get.self, .init()).value?.guide, shows(guide) {
            Panel(title: "Setup guide") {
                Text(guide.overviewLine)
                    .font(.secondaryText)
                    .foregroundStyle(.fgMuted)
            } actions: {
                Button("Open Guide…") { model.setupGuideNode = node.id }
                    .controlSize(.small)
            }
        }
    }

    private func shows(_ guide: WsModel.SetupGuide) -> Bool {
        let offer = SetupGuideOffer(status: guide.status)
        return offer == place || (offer == .open && place == .first)
    }
}

/// Keeps what the panels show fresh. Behind the page, so that a server without a guide leaves no gap on it.
struct SetupGuideRefresher: View {
    var queries: NodeQueries

    var body: some View {
        if queries.supports(capability: .setupGuide) == .yes {
            Color.clear.observing(queries.query(Ws.Setup.Guide.Get.self, .init()))
        }
    }
}
