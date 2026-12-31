public import AppKit
public import SwiftUI

/// The realm, live: what is connected, what is moving and what is wrong. Give it a new ``FlowScene`` whenever the
/// figures change; it eases from one to the next and rests when there is nothing to show.
///
/// Pointing at a node shows its figures and a click selects it (`onSelect`, `nil` when nothing is selected any more). A
/// double click or Return flies to a server and opens its vaults and buckets, Escape flies back; on anything else it
/// asks the host to open it (`onOpen`). Pinching and scrolling zoom, dragging moves a zoomed view, the arrow keys and
/// Tab walk from node to node.
///
/// Under Reduce Motion, in Low Power Mode and on a hot Mac it is one composed still, redrawn when something changes.
/// VoiceOver finds every node where it stands, with its state and figures in words.
public struct FlowView: NSViewRepresentable {
    private let scene: FlowScene
    private let zoomsOnScroll: Bool
    private let onSelect: ((FlowNode.ID?) -> Void)?
    private let onOpen: ((FlowNode.ID) -> Void)?

    /// `zoomsOnScroll`: off where the realm stands in a page that scrolls, so the page keeps its scrolling.
    public init(_ scene: FlowScene, zoomsOnScroll: Bool = true, onSelect: ((FlowNode.ID?) -> Void)? = nil,
                onOpen: ((FlowNode.ID) -> Void)? = nil) {
        self.scene = scene
        self.zoomsOnScroll = zoomsOnScroll
        self.onSelect = onSelect
        self.onOpen = onOpen
    }

    public func makeNSView(context: Context) -> NSView { FlowCanvas() }

    public func updateNSView(_ view: NSView, context: Context) {
        guard let canvas = view as? FlowCanvas else { return }
        canvas.zoomsOnScroll = zoomsOnScroll
        canvas.onSelect = onSelect
        canvas.onOpen = onOpen
        canvas.reduceMotion = context.environment.accessibilityReduceMotion
        canvas.show(scene)
    }

    public static func dismantleNSView(_ view: NSView, coordinator: ()) { (view as? FlowCanvas)?.stop() }
}

/// A page header's living backdrop: the plate (or a realm drawn from nothing) with slow light through mist, tinted for
/// the node and reacting to its state. The left stays dark enough for a title. Purely decorative, so VoiceOver skips it.
public struct HeaderArtView: View {
    private let art: HeaderArt
    private let image: CGImage?
    private let collapse: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `collapse`: 0 at rest, 1 when the header is at its smallest; the picture lags behind the page.
    public init(_ art: HeaderArt, image: CGImage? = nil, collapse: Double = 0) {
        self.art = art
        self.image = image
        self.collapse = collapse
    }

    public var body: some View {
        Backdrop(art: art, image: image, collapse: reduceMotion ? 0 : collapse, reduceMotion: reduceMotion)
            .accessibilityHidden(true)
    }

    private struct Backdrop: NSViewRepresentable {
        var art: HeaderArt
        var image: CGImage?
        var collapse: Double
        var reduceMotion: Bool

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
