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

    public init(plate: Plate = .midnightGate, tint: Tint = .cyan, state: FlowNode.State = .healthy, bytesPerSecond: Double = 0) {
        self.state = state
        self.bytesPerSecond = bytesPerSecond
        self.tint = tint
        self.plate = plate
    }

    /// The light of one server's gate. All sit beside the product's cyan and none is a status colour.
    public enum Tint: Int, Sendable, Hashable, CaseIterable {
        case cyan, glacier, fjord, dusk, tide

        /// The same node has the same light on every Mac and every launch.
        public init(nodeID: String) {
            self = Self.allCases[min(Int(FlowSimulation.hash(nodeID) * Double(Self.allCases.count)), Self.allCases.count - 1)]
        }

        var color: SIMD3<Float> {
            switch self {
            case .cyan: FlowPalette.cyan
            case .glacier: FlowPalette.hex(0x9BDCF5)
            case .fjord: FlowPalette.hex(0x4FA8F7)
            case .dusk: FlowPalette.hex(0x8C9BFA)
            case .tide: FlowPalette.hex(0x29D0DC)
            }
        }
    }

    /// Where things are in a plate, in fractions of its width and height from the top left.
    public struct Plate: Sendable, Hashable {
        /// Where the light comes from, and what stays in view when the header is cropped.
        public var focus: CGPoint
        /// The falling water; empty for none.
        public var falls: CGRect

        public init(focus: CGPoint, falls: CGRect = .zero) {
            self.focus = focus
            self.falls = falls
        }

        /// The server and vault pages' plate.
        public static let midnightGate = Plate(focus: CGPoint(x: 0.78, y: 0.47), falls: CGRect(x: 0.48, y: 0.52, width: 0.40, height: 0.48))
        /// Home's plate.
        public static let theCrossing = Plate(focus: CGPoint(x: 0.75, y: 0.15), falls: CGRect(x: 0.84, y: 0.36, width: 0.16, height: 0.20))
    }
}
