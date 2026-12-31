import Foundation
import simd

/// The nodes as things to point at and step through. Places are in any one unit, y down; pure, so clicks and keys are
/// tested without a view.
struct FlowTargets: Sendable {
    struct Target: Sendable { var id: FlowNode.ID, center: SIMD2<Double>, radius: Double }
    enum Direction: Sendable, CaseIterable { case left, right, up, down }

    /// In reading order (`FlowScene.readingOrder`).
    var all: [Target] = []

    /// The node under a point: a little outside its ring counts, and the nearest wins.
    func hit(_ point: SIMD2<Double>) -> FlowNode.ID? {
        all.map { (id: $0.id, distance: simd_distance($0.center, point), reach: $0.radius * 1.5) }
            .filter { $0.distance < $0.reach }.min { $0.distance < $1.distance }?.id
    }

    /// The nearest node that way, ones straight ahead before ones off to the side; `nil` at the edge.
    func next(_ direction: Direction, from id: FlowNode.ID) -> FlowNode.ID? {
        guard let start = all.first(where: { $0.id == id }) else { return all.first?.id }
        let way: SIMD2<Double> = switch direction { case .left: [-1, 0]; case .right: [1, 0]; case .up: [0, -1]; case .down: [0, 1] }
        return all.filter { $0.id != id }.compactMap { target -> (FlowNode.ID, Double)? in
            let d = target.center - start.center, ahead = simd_dot(d, way), aside = simd_length(d - way * ahead)
            return ahead > 1e-6 && aside < ahead * 2.2 ? (target.id, ahead + aside * 1.8) : nil
        }.min { $0.1 < $1.1 }?.0
    }

    /// The next or previous in reading order; `nil` past either end, where Tab leaves the view.
    func step(_ by: Int, from id: FlowNode.ID?) -> FlowNode.ID? {
        guard let id, let i = all.firstIndex(where: { $0.id == id }) else { return by > 0 ? all.first?.id : all.last?.id }
        return all.indices.contains(i + by) ? all[i + by].id : nil
    }
}
