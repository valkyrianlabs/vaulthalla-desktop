import SwiftUI
import VHHome

/// Home, the app's opening page (design/lite-node.md, step 10): this Mac, its servers, their vaults and buckets, as a live
/// map or as a list of the same. Every rule is ``HomeDashboard``'s and ``HomeRealm``'s; this view only chooses the way.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// What the person picked; empty: what fits (``HomePresentation/automatic(width:voiceOver:reduceMotion:reduceTransparency:)``).
    @AppStorage("homePresentation") private var chosen = ""
    /// A stalled round is told by time passing, not by news: looked at again now and then.
    @State private var now = Date.now

    var body: some View {
        GeometryReader { proxy in
            let automatic = HomePresentation.automatic(width: proxy.size.width, voiceOver: voiceOver, reduceMotion: reduceMotion,
                                                       reduceTransparency: reduceTransparency)
            let shown = HomePresentation(rawValue: chosen) ?? automatic
            let home = model.home(now: now)
            Group {
                switch shown {
                case .map: HomeMap(home: home, showList: { choose(.list, automatic: automatic) })
                case .list: HomeList(home: home)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    let other: HomePresentation = shown == .map ? .list : .map
                    Button(other == .list ? "Show as List" : "Show as Map", systemImage: other == .list ? "list.bullet" : "point.3.connected.trianglepath.dotted") {
                        choose(other, automatic: automatic)
                    }
                    .help(other == .list ? "Show the same as a list" : "Show this Mac, your servers and their vaults as a live map")
                }
            }
        }
        .background { HomeFreshness() }
        #if DEBUG
        .task { await HomePreviewData.play { now = .now } }
        #endif
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                now = .now
            }
        }
    }

    private func choose(_ picked: HomePresentation, automatic: HomePresentation) {
        chosen = HomePresentation.choice(picking: picked, automatic: automatic)?.rawValue ?? ""
    }
}

#if DEBUG
#Preview("Home") {
    HomeView()
        .environment(PreviewSamples.liveModel())
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1180, height: 860)
}

#Preview("Home · nothing yet") {
    HomeView()
        .environment(PreviewSamples.model(nodes: []))
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 900, height: 600)
}
#endif
