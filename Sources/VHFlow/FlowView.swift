public import AppKit
public import CoreGraphics
public import Observation
public import SwiftUI

/// The realm, live: what is connected, what is moving and what is wrong. Give it a new ``FlowScene`` whenever the
/// figures change; it eases from one to the next and rests when there is nothing to show.
///
/// Pointing at a node shows its figures and a click selects it (``FlowNavigator/selected``). A double click or Return
/// asks the host to open it (`onOpen`); what the host has no page for, and Space on a server, flies there and opens its
/// vaults and buckets. Escape steps back: out of a zoom, away from the server, then nothing selected. Pinching and
/// scrolling zoom, dragging moves a zoomed view, the arrow keys and Tab walk from node to node.
///
/// What just happened shows once where it happened (``FlowNavigator/play(_:)``).
///
/// Under Reduce Motion, in Low Power Mode, on a hot Mac and while another window is in front it is one composed still, redrawn when something changes; what
/// happened stands beside its place for a few seconds. Increase Contrast clears lines and names, Reduce Transparency takes
/// the mist and the reflection away.
/// VoiceOver finds every node where it stands, with its state and figures in words.
public struct FlowView: NSViewRepresentable {
    private let scene: FlowScene
    private let zoomsOnScroll: Bool
    private let corner: CGSize
    private let cover: CGRect?
    private let memory: FlowMemory?
    private let navigator: FlowNavigator?
    private let onOpen: ((FlowNode.ID) -> Bool)?

    /// `zoomsOnScroll`: off where the realm stands in a page that scrolls, so the page keeps its scrolling. `corner`: the
    /// upper left part of the view the host writes in, in points; no node or name stands there. `cover`: what the host laid
    /// over the view, in points from the top left: no name goes under it. `memory` keeps everybody's place until the app runs
    /// again. `onOpen` says whether the host had something to open.
    public init(_ scene: FlowScene, zoomsOnScroll: Bool = true, corner: CGSize = .zero, cover: CGRect? = nil, memory: FlowMemory? = nil,
                navigator: FlowNavigator? = nil,
                onOpen: ((FlowNode.ID) -> Bool)? = nil) {
        self.scene = scene
        self.zoomsOnScroll = zoomsOnScroll
        self.corner = corner
        self.cover = cover
        self.memory = memory
        self.navigator = navigator
        self.onOpen = onOpen
    }

    public func makeNSView(context: Context) -> NSView { FlowCanvas() }

    public func updateNSView(_ view: NSView, context: Context) {
        guard let canvas = view as? FlowCanvas else { return }
        canvas.zoomsOnScroll = zoomsOnScroll
        canvas.corner = corner
        canvas.cover = cover
        canvas.memory = memory
        canvas.navigator = navigator
        navigator?.canvas = canvas
        canvas.onOpen = onOpen
        canvas.reduceMotion = context.environment.accessibilityReduceMotion
        canvas.look = FlowLook(increasesContrast: context.environment.colorSchemeContrast == .increased,
                               reducesTransparency: context.environment.accessibilityReduceTransparency)
        canvas.show(scene)
    }

    public static func dismantleNSView(_ view: NSView, coordinator: ()) { (view as? FlowCanvas)?.stop() }
}

/// What the person is looking at in a ``FlowView``, and the host's way to change it (a card's buttons).
@MainActor
@Observable
public final class FlowNavigator {
    public fileprivate(set) var selected: FlowNode.ID?
    /// Where the selected node comes to rest, 0 to 1 from the view's top left: a card stands on the other side.
    public fileprivate(set) var place: CGPoint?
    /// The server (or this Mac) the camera is with.
    public fileprivate(set) var focused: FlowNode.ID?
    @ObservationIgnored weak var canvas: FlowCanvas?

    public init() {}

    public func select(_ id: FlowNode.ID?) { canvas?.choose(id) }
    /// Flies to a server or this Mac, or back to the whole realm.
    public func fly(to id: FlowNode.ID?) { canvas?.fly(to: id) }

    /// Shows what just happened, each once: a pulse along its link or a flare at its node (``FlowEvent``).
    public func play(_ events: [FlowEvent]) { canvas?.play(events) }

    /// How much of the realm a card on `rect` (in points from the view's top left) would hide, once everything is at rest.
    public func hidden(by rect: CGRect) -> Double { canvas?.hidden(by: rect) ?? 0 }

    func report(selected: FlowNode.ID?, place: CGPoint?, focused: FlowNode.ID?) {
        // The place first: who watches the selection reads it.
        if self.place != place { self.place = place }
        if self.focused != focused { self.focused = focused }
        if self.selected != selected { self.selected = selected }
    }
}

/// Where the realm's places are kept while the app doesn't run: people find things by where they were.
@MainActor
public final class FlowMemory {
    private let load: () -> Data?
    private let save: (Data) -> Void
    private var last: Kept?

    /// Where everybody stands, and on which side each name is.
    struct Kept: Sendable, Codable, Equatable {
        var layout: RealmLayout.Memory
        var names = FlowWords.Usual()
    }

    public init(load: @escaping () -> Data?, save: @escaping (Data) -> Void) {
        self.load = load
        self.save = save
    }

    /// In the app's preferences.
    public convenience init(key: String, defaults: UserDefaults = .standard) {
        self.init(load: { defaults.data(forKey: key) }, save: { defaults.set($0, forKey: key) })
    }

    var kept: Kept? {
        guard let data = load() else { return nil }
        // Written before names were kept: only the places.
        return (try? JSONDecoder().decode(Kept.self, from: data))
            ?? (try? JSONDecoder().decode(RealmLayout.Memory.self, from: data)).map { Kept(layout: $0) }
    }

    func keep(_ memory: Kept) {
        guard memory != last else { return }
        last = memory
        if let data = try? JSONEncoder().encode(memory) { save(data) }
    }
}

/// A page header's living backdrop: the plate (or a realm drawn from nothing) with slow light through mist, tinted for
/// the node and reacting to its state. The left stays dark enough for a title. Purely decorative, so VoiceOver skips it.
public struct HeaderArtView: View {
    private let art: HeaderArt
    private let image: CGImage?
    private let collapse: Double
    private let isHeld: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `collapse`: 0 at rest, 1 when the header is at its smallest; the picture lags behind the page. `isHeld`: it has
    /// scrolled out of view, so it draws nothing.
    public init(_ art: HeaderArt, image: CGImage? = nil, collapse: Double = 0, isHeld: Bool = false) {
        self.isHeld = isHeld
        self.art = art
        self.image = image
        self.collapse = collapse
    }

    public var body: some View {
        Backdrop(art: art, image: image, collapse: reduceMotion ? 0 : collapse, reduceMotion: reduceMotion, isHeld: isHeld)
            .accessibilityHidden(true)
    }

    private struct Backdrop: NSViewRepresentable {
        var art: HeaderArt
        var image: CGImage?
        var collapse: Double
        var reduceMotion: Bool
        var isHeld: Bool

        @MainActor final class Coordinator {
            var art = HeaderArt()
            var image: CGImage?
            var collapse = 0.0
            var renderer: HeaderArtRenderer?
        }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeNSView(context: Context) -> MetalCanvas {
            let coordinator = context.coordinator
            return MetalCanvas { gpu in
                let renderer = HeaderArtRenderer(gpu: gpu)
                renderer.setPlate(coordinator.image)
                renderer.scroll = coordinator.collapse
                renderer.show(coordinator.art)
                coordinator.renderer = renderer
                return renderer
            }
        }

        func updateNSView(_ view: MetalCanvas, context: Context) {
            let coordinator = context.coordinator
            view.reduceMotion = reduceMotion
            view.isHeld = isHeld
            guard coordinator.art != art || coordinator.image !== image || coordinator.collapse != collapse else { return }
            if coordinator.image !== image { coordinator.renderer?.setPlate(image) }
            (coordinator.art, coordinator.image, coordinator.collapse) = (art, image, collapse)
            coordinator.renderer?.scroll = collapse
            coordinator.renderer?.show(art)
            view.contentChanged()
        }

        static func dismantleNSView(_ view: MetalCanvas, coordinator: Coordinator) { view.stop() }
    }
}
