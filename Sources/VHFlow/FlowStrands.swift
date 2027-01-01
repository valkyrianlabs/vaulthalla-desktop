import Foundation
import simd

/// The shape of the bridges between nodes.
extension FlowSimulation {
    // MARK: Curves

    struct Curve {
        var points: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)
        /// Where the strand leaves one node's rim and meets the other's, in curve parameters.
        var trim: (Double, Double)

        func at(_ s: Double) -> SIMD3<Double> {
            let u = 1 - s
            return points.0 * (u * u * u) + points.1 * (3 * u * u * s) + points.2 * (3 * u * s * s) + points.3 * (s * s * s)
        }
    }

    /// A bridge between two nodes: it rises from the plane and bows to one side by `bow` times its length.
    static func curve(_ a: NodeState, _ b: NodeState, bow: Double) -> Curve {
        curve(from: a.world, to: b.world, bow: bow, radii: (radius(a.node.kind), radius(b.node.kind)))
    }

    static func curve(from p0: SIMD3<Double>, to p3: SIMD3<Double>, bow: Double, radii: (Double, Double)) -> Curve {
        let along = p3 - p0, length = max(simd_length(along), 0.001)
        let rise = SIMD3(0, 0.16 * length + 0.06, 0) + SIMD3(-along.z, 0, along.x) * bow
        let p1 = p0 + along * 0.30 + rise, p2 = p0 + along * 0.70 + rise
        let start = 1.10 * radii.0 / (3 * simd_distance(p0, p1)), end = 1.10 * radii.1 / (3 * simd_distance(p2, p3))
        return Curve(points: (p0, p1, p2, p3), trim: (min(start, 0.4), 1 - min(end, 0.4)))
    }

    /// The bow that keeps a strand clear of every node and name it doesn't belong to; the gentlest one that does.
    func clearBow(_ from: String, _ to: String, keeping current: Double?) -> Double {
        guard let a = nodes[from], let b = nodes[to] else { return 0 }
        let start = Self.world(a.target, a.node.kind), end = Self.world(b.target, b.node.kind)
        let others = nodes.values.filter { !$0.leaving && !$0.isAway && $0.node.id != from && $0.node.id != to }
        let spans = scene.links.compactMap { link -> (SIMD2<Double>, SIMD2<Double>)? in
            guard Set([link.from, link.to]).isDisjoint(with: [from, to]), let c = nodes[link.from], let d = nodes[link.to], !c.isAway, !d.isAway else { return nil }
            return (c.target, d.target)
        }
        func cost(_ bow: Double) -> Double {
            let curve = Self.curve(from: start, to: end, bow: bow, radii: (0, 0))
            // Where the camera sees the bridge over the plane: height reads as distance.
            let path = (0...16).map { i -> SIMD2<Double> in
                let p = curve.at(Double(i) / 16)
                return SIMD2(p.x, p.z - p.y / tan(FlowCamera.pitch))
            }
            var worst: [Double] = []
            for other in others {
                // The name hangs in front of the node: count both as one round.
                let middle = other.target + SIMD2(0, 0.6 * Self.radius(other.node.kind)), need = Self.radius(other.node.kind) * 2 + 0.20
                let nearest = path[1..<16].map { simd_distance($0, middle) }.min() ?? need
                if nearest < need { worst.append((need - nearest) / need * (other.node.kind == .thisMac ? 2.5 : 1)) }
            }
            // Its own ends' names too.
            for end in [a, b] {
                let name = end.target + SIMD2(0, Self.radius(end.node.kind) * 1.3 + 0.17), need = 0.24
                let nearest = path.map { simd_length(($0 - name) * SIMD2(0.7, 1)) }.min() ?? need
                if nearest < need { worst.append((need - nearest) / need * 0.45) }
            }
            // Crossing another link is the smaller evil, but one all the same.
            let crossings = spans.reduce(0) { n, span in
                n + (zip(path, path.dropFirst()).contains { Self.cross($0, $1, span.0, span.1) } ? 1 : 0)
            }
            return worst.sorted().reduce(0, +) + Double(crossings) * 0.8 + abs(bow) * 0.35
        }
        let lean = Self.hash(from + to) < 0.5 ? -1.0 : 1.0
        var best = (bow: 0.10 * lean, cost: cost(0.10 * lean))
        for size in stride(from: 0.10, through: 0.90, by: 0.08) {
            for side in [lean, -lean] {
                let c = cost(size * side)
                if c < best.cost - 0.02 { best = (size * side, c) }
            }
        }
        // What already hangs well stays.
        if let current, cost(current) < best.cost + 0.12 { return current }
        return best.bow
    }

    /// Whether two segments cross.
    static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>) -> Bool {
        func side(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Double { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        return side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0
    }
}
