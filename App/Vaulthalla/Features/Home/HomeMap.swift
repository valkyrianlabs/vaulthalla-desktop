import SwiftUI
import VHCore
import VHFlow
import VHHome

/// Home's live map: the realm fills the page, the state stands in the upper left corner it keeps free, and what is selected
/// says more in a card. Escape steps back, Return and a double click open, as ``FlowView`` has it.
struct HomeMap: View {
    var home: AppModel.Home
    var showList: () -> Void

    @Environment(AppModel.self) private var model
    @State private var navigator = FlowNavigator()
    @State private var pulse = HomePulse()
    @State private var corner = CGSize.zero
    /// The card on screen, in the corner where it hides the least of the map.
    @State private var shown: Shown?
    @State private var cardSize = CGSize(width: HomeCard.width, height: 250)
    @State private var size = CGSize.zero

    private struct Shown: Equatable {
        var id: FlowNode.ID
        var corner: Alignment
        /// Where its node stands, seen from the card: it comes from there.
        var from: UnitPoint
    }

    private static let memory = FlowMemory(key: "homeMapPlaces")
    private static let margin = 20.0

    var body: some View {
        let welcome = home.dashboard.welcome
        FlowView(home.realm.scene, corner: corner, cover: cover, memory: Self.keptPlaces(), navigator: navigator, onOpen: open)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0; place() }
            .overlay(alignment: .topLeading) {
                HomeMapSummary(dashboard: home.dashboard, showList: showList)
                    .onGeometryChange(for: CGSize.self) { Self.steps($0.size) } action: { corner = $0 }
            }
            .overlay {
                if welcome == nil, let shown, let card = home.realm.cards[shown.id] {
                    HomeCard(card: card, navigator: navigator)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { cardSize = $0 }
                        .padding(Self.margin)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: shown.corner)
                        .id("\(shown.id) \(shown.corner)")
                        .transition(Motion.isReduced ? .opacity : .opacity.combined(with: .scale(scale: 0.97, anchor: shown.from)))
                }
            }
            .overlay(alignment: .bottom) {
                if let welcome {
                    HomeInvitation(welcome: welcome).padding(28)
                } else if navigator.focused != nil {
                    Button("Whole Map", systemImage: "arrow.down.left.and.arrow.up.right") { navigator.fly(to: nil) }
                        .help("Back to everything (Escape)")
                        .padding(20)
                        .transition(.opacity)
                }
            }
            .onChange(of: home.realm, initial: true) { navigator.play(pulse.take(home.realm)) }
            .onChange(of: navigator.selected) { place() }
            .onChange(of: navigator.focused) { place() }
            // The map's own dark goes on behind the title.
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .animation(Motion.fade(.base), value: shown)
            .animation(Motion.fade(), value: navigator.focused)
            #if DEBUG
            .task {
                guard let id = UserDefaults.standard.string(forKey: "VHDebugHomeSelect") else { return }
                try? await Task.sleep(for: .seconds(1))
                navigator.select(id)
            }
            #endif
    }

    private static func keptPlaces() -> FlowMemory? {
        #if DEBUG
        // PREVIEW DATA has a realm of its own; `-VHDebugHomeMemory YES` keeps its places too, to check that they stay.
        if UserDefaults.standard.string(forKey: "VHDebugHome") != nil, !UserDefaults.standard.bool(forKey: "VHDebugHomeMemory") { return nil }
        #endif
        return memory
    }

    // MARK: The card's corner

    private func frame(_ corner: Alignment) -> CGRect {
        CGRect(x: corner.horizontal == .leading ? Self.margin : size.width - Self.margin - cardSize.width,
               y: corner.vertical == .top ? Self.margin : size.height - Self.margin - cardSize.height,
               width: cardSize.width, height: cardSize.height)
    }

    private var cover: CGRect? { shown.map { frame($0.corner) } }

    /// Chooses again when something else is selected, the camera flies or the window changes; a corner that is as good as
    /// another stays.
    private func place() {
        guard let id = navigator.selected, size.width > 0 else { shown = nil; return }
        let at = navigator.place ?? CGPoint(x: 0.5, y: 0.5)
        // Away from what it is about first.
        let corners: [Alignment] = at.x < 0.5 ? [.bottomTrailing, .topTrailing, .bottomLeading] : [.bottomLeading, .bottomTrailing, .topTrailing]
        func cost(_ i: Int) -> Double {
            navigator.hidden(by: frame(corners[i])) + Double(i) * 0.3 - (shown?.id == id && shown?.corner == corners[i] ? 0.8 : 0)
        }
        let best = corners.indices.min { cost($0) < cost($1) } ?? 0
        let card = frame(corners[best])
        let from = UnitPoint(x: (at.x * size.width - card.minX) / card.width, y: (at.y * size.height - card.minY) / card.height)
        if shown?.id != id || shown?.corner != corners[best] { shown = Shown(id: id, corner: corners[best], from: from) }
    }

    private func open(_ id: FlowNode.ID) -> Bool {
        guard let target = home.realm.cards[id]?.target else { return false }
        model.open(target)
        return true
    }

    /// In steps, so a figure that gets a digit longer doesn't move the camera.
    private static func steps(_ size: CGSize) -> CGSize {
        CGSize(width: (size.width / 40).rounded(.up) * 40, height: (size.height / 20).rounded(.up) * 20)
    }
}

// MARK: - The state, in a sentence

private struct HomeMapSummary: View {
    var dashboard: HomeDashboard
    var showList: () -> Void

    var body: some View {
        let glance = dashboard.glance, items = dashboard.attention
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(glance.title)
                    .font(.pageTitle)
                    .foregroundStyle(.fg)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .accessibilityAddTraits(.isHeader)
                let words = dashboard.welcome == nil ? glance.facts.map { $0.replacing(" ", with: "\u{00A0}") }.joined(separator: "\u{00A0} ·  ") : dashboard.headline
                if !words.isEmpty {
                    Text(words)
                        .font(.secondaryText)
                        .foregroundStyle(.fgMuted)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .allowsHitTesting(false)
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items.prefix(HomeDashboard.attentionShown)) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            HomeMapAttention(item: item)
                            if case .finding(let node, let alert) = item.target { FindingActionsMenu(alert: alert, node: node) }
                        }
                    }
                    if items.count > HomeDashboard.attentionShown {
                        Button("and \(items.count - HomeDashboard.attentionShown) more", action: showList)
                            .buttonStyle(.plain)
                            .font(.secondaryText)
                            .foregroundStyle(.accentText)
                            .padding(.leading, 34)
                            .padding(.top, 2)
                            .help("Show everything as a list")
                    }
                }
                .padding(.leading, -8)
            }
        }
        .frame(maxWidth: 380, alignment: .leading)
        .padding(.leading, Theme.pagePadding)
        .padding([.top, .trailing, .bottom], 22)
        .background(alignment: .topLeading) {
            // Quiet under the words, gone before the map.
            EllipticalGradient(colors: [.canvas.opacity(0.85), .canvas.opacity(0.6), .canvas.opacity(0)], center: .topLeading, startRadiusFraction: 0, endRadiusFraction: 1)
                .padding([.trailing, .bottom], -140)
                .allowsHitTesting(false)
        }
    }
}

private struct HomeMapAttention: View {
    var item: HomeDashboard.Attention

    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        Button { model.follow(item.target) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: item.tone.symbol)
                    .foregroundStyle(item.tone.status.color)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.bodyText.weight(.medium)).foregroundStyle(.fg).lineLimit(2).multilineTextAlignment(.leading)
                    Text(item.subject).font(.secondaryText).foregroundStyle(.fgMuted).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.secondaryText)
                    .foregroundStyle(hovering ? Color.fgMuted : Color.fgFaint)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(hovering ? Color.surface3 : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusControl))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(item.message ?? item.title)
    }
}

// MARK: - What is selected

/// What it is, how it stands, its figures, and the way in.
private struct HomeCard: View {
    static let width = 292.0

    var card: HomeRealm.Card
    var navigator: FlowNavigator

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.place.uppercased()).eyebrow().foregroundStyle(.fgSubtle).lineLimit(1)
                    Text(card.name).font(.groupTitle).foregroundStyle(.fg).lineLimit(2)
                }
                Spacer(minLength: 4)
                Button("Close", systemImage: "xmark") { navigator.select(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.fgSubtle)
                    .help("Close (Escape)")
            }
            StatusBadge(label: card.status, tone: card.tone.status)
            if let note = card.note {
                Text(note).font(.secondaryText).foregroundStyle(.fgMuted).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if !card.facts.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                    ForEach(card.facts.prefix(6), id: \.self) { fact in
                        GridRow {
                            Text(fact.term).foregroundStyle(.fgSubtle).lineLimit(1).truncationMode(.middle)
                            Text(fact.value).foregroundStyle(.fg).monospacedDigit().lineLimit(1)
                        }
                    }
                }
                .font(.secondaryText)
            }
            if card.target != nil || card.opensUp {
                HStack(spacing: 8) {
                    if let target = card.target {
                        Button(openTitle(target)) { model.open(target) }
                            .buttonStyle(.borderedProminent)
                            .tint(.accentFill)
                            .help("Open (Return or a double click)")
                    }
                    if case .vault(let node, let vault)? = card.target {
                        Button("Details") { model.showVault(vault, on: node) }.help("Its page, with settings")
                    }
                    if card.opensUp, navigator.focused != card.id {
                        Button("Look Inside") { navigator.fly(to: card.id) }.help("Fly to it (Space)")
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(16)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.canvasRaised.opacity(reduceTransparency ? 1 : 0.94), in: RoundedRectangle(cornerRadius: Theme.radiusCard))
        .overlay { RoundedRectangle(cornerRadius: Theme.radiusCard).strokeBorder(Color.lineStrong, lineWidth: 1) }
        .shadow(color: .black.opacity(0.45), radius: 24, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(card.name), \(card.status)")
    }

    private func openTitle(_ target: HomeRealm.Target) -> String {
        switch target {
        case .pair: "Pair…"
        case .vault: "Open Files"
        case .vaults: "Show Vaults"
        case .sync: "Open Sync"
        case .server, .thisMacVaults: "Open"
        }
    }
}

// MARK: - Nothing paired yet

/// This Mac alone in its realm, and what to do first.
private struct HomeInvitation: View {
    var welcome: HomeDashboard.Welcome

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 12) {
            if welcome.connectingToLocalServer, welcome.unpaired.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Connecting to this Mac's server").font(.groupTitle).foregroundStyle(.fg)
                }
                Text("Desktop is pairing with it through your macOS account, so there's no code to compare.")
                    .font(.secondaryText).foregroundStyle(.fgMuted)
            } else {
                Text(welcome.unpaired.isEmpty ? "Your servers will appear here" : "Pair this Mac with a server")
                    .font(.groupTitle).foregroundStyle(.fg)
                Text("Add a Vaulthalla server from your network or by its address. This Mac pairs with it once.")
                    .font(.secondaryText).foregroundStyle(.fgMuted)
                HStack(spacing: 10) {
                    ForEach(welcome.unpaired.prefix(2)) { node in
                        Button("Pair with \(node.name)…") { model.presentPairing(for: node.id) }
                    }
                    Button("Add Node…") { model.presentAddNode() }
                        .buttonStyle(.borderedProminent)
                        .tint(.accentFill)
                        .disabled(model.registryProblem != nil)
                    if welcome.offersThisMac {
                        Button("Vaults on This Mac") { model.showThisMacVaults() }
                    }
                }
                .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .background(Color.canvasRaised.opacity(0.9), in: RoundedRectangle(cornerRadius: Theme.radiusPanel))
        .overlay { RoundedRectangle(cornerRadius: Theme.radiusPanel).strokeBorder(Color.line, lineWidth: 1) }
    }
}
