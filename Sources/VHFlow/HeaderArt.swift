public import CoreGraphics
import Foundation

/// What a page header's backdrop shows: whose page it is, how that node is, and the plate behind it. Decoration that
/// tells the truth: it reacts to what is known and never carries a status alone; the title and its symbol do.
public struct HeaderArt: Sendable, Hashable {
    public var state: FlowNode.State
    /// Bytes per second through this node now: more light, nothing else.
    public var bytesPerSecond: Double
    /// The colour of the node's own light. Take one from ``Tint/init(nodeID:)``.
    public var tint: Tint
    public var plate: Plate
    /// Where the page's title and lines stand, in fractions of the header from the top left. The picture is held dark
    /// enough there for the faintest text colour to keep a contrast of 4.5:1, whatever the plate and the tint.
    public var words: CGRect
    /// How often the node has come back while somebody looked. One more sends a light round the gate's ring, once.
    public var returns = 0

    public init(plate: Plate = .midnightGate, tint: Tint = .cyan, state: FlowNode.State = .healthy, bytesPerSecond: Double = 0,
                words: CGRect = CGRect(x: 0, y: 0, width: 0.44, height: 1)) {
        self.state = state
        self.bytesPerSecond = bytesPerSecond
        self.tint = tint
        self.plate = plate
        self.words = words
    }

    /// The most light (relative luminance) the picture may have under words: WCAG's formula solved for `FlowPalette.textFaint`
    /// at 4.5:1, less a little for the grain and rounding.
    static let mostLightUnderWords = (FlowPalette.luminance(FlowPalette.textFaint) + 0.05) / 4.5 - 0.05 - 0.002

    /// The light of one server's gate. One rule makes all five from the product's cyan (`FlowPalette.cyan`): its hue
    /// turned (OKLCH), as colourful as it is, and darker only where sRGB can't show that so bright. Away from the healthy green
    /// there is room for steps of 30 degrees, which nobody takes for one another; towards it for one of 15. None comes near a
    /// status colour (tested).
    public enum Tint: Int, Sendable, Hashable, CaseIterable {
        case cyan, glacier, fjord, dusk, tide

        /// The same node has the same light on every Mac and every launch.
        public init(nodeID: String) {
            self = Self.allCases[min(Int(FlowSimulation.hash(nodeID) * Double(Self.allCases.count)), Self.allCases.count - 1)]
        }

        var degrees: Double { switch self { case .tide: -15; case .cyan: 0; case .glacier: 30; case .fjord: 60; case .dusk: 90 } }

        var color: SIMD3<Float> { Self.colors[rawValue] }
        private static let colors = allCases.map { $0 == .cyan ? FlowPalette.cyan : FlowPalette.turned(FlowPalette.cyan, degrees: $0.degrees) }
    }

    /// Where things are in a plate, in fractions of its width and height from the top left.
    public struct Plate: Sendable, Hashable {
        /// Where the light comes from, and what stays in view when the header is cropped.
        public var focus: CGPoint
        /// The falling water; empty for none.
        public var falls: CGRect
        /// The ring of light round the focus, as a part of the plate's height; 0 for none.
        public var ring = 0.0

        public init(focus: CGPoint, falls: CGRect = .zero, ring: Double = 0) {
            self.focus = focus
            self.falls = falls
            self.ring = ring
        }

        /// The server and vault pages' plate.
        public static let midnightGate = Plate(focus: CGPoint(x: 0.78, y: 0.47), falls: CGRect(x: 0.48, y: 0.52, width: 0.40, height: 0.48), ring: 0.19)
        /// Home's plate.
        public static let theCrossing = Plate(focus: CGPoint(x: 0.75, y: 0.15), falls: CGRect(x: 0.84, y: 0.36, width: 0.16, height: 0.20))
    }
}
