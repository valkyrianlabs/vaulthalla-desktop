public import SwiftUI

/// The realm, live: what is connected, what is moving and what is wrong. Give it a new ``FlowScene`` whenever the
/// figures change; it eases from one to the next and rests when there is nothing to show.
///
/// Under Reduce Motion, in Low Power Mode and on a hot Mac it is one composed still, redrawn when the figures change.
/// VoiceOver reads the scene as a list.
public struct FlowView: View {
    private let scene: FlowScene
    private let onSelect: ((FlowNode.ID) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ scene: FlowScene, onSelect: ((FlowNode.ID) -> Void)? = nil) {
        self.scene = scene
        self.onSelect = onSelect
    }

    public var body: some View {
        Realm(scene: scene, reduceMotion: reduceMotion, onSelect: onSelect)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Servers, vaults and transfers")
            .accessibilityChildren {
                VStack {
                    ForEach(scene.spokenLines, id: \.id) { line in
                        if let onSelect, scene.nodes.contains(where: { $0.id == line.id }) {
                            Button(line.text) { onSelect(line.id) }
                        } else {
                            Text(line.text)
                        }
                    }
                }
            }
    }

    private struct Realm: NSViewRepresentable {
        var scene: FlowScene
        var reduceMotion: Bool
        var onSelect: ((FlowNode.ID) -> Void)?

        @MainActor final class Coordinator {
            var scene = FlowScene()
            var renderer: FlowRenderer?
            var onSelect: ((FlowNode.ID) -> Void)?
        }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeNSView(context: Context) -> MetalCanvas {
            let coordinator = context.coordinator
            return MetalCanvas { gpu in
                let renderer = FlowRenderer(gpu: gpu)
                renderer.show(coordinator.scene)
                coordinator.renderer = renderer
                return renderer
            }
        }

        func updateNSView(_ view: MetalCanvas, context: Context) {
            let coordinator = context.coordinator
            coordinator.onSelect = onSelect
            view.onClick = onSelect == nil ? nil : { [weak coordinator] point in
                if let coordinator, let id = coordinator.renderer?.node(at: point) { coordinator.onSelect?(id) }
            }
            view.reduceMotion = reduceMotion
            guard coordinator.scene != scene else { return }
            coordinator.scene = scene
            coordinator.renderer?.show(scene)
            view.contentChanged()
        }

        static func dismantleNSView(_ view: MetalCanvas, coordinator: Coordinator) { view.stop() }
    }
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
