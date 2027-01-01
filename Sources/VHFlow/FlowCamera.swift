import Foundation
import simd

/// The realm's camera: above and in front, drifting a few degrees over a minute so the depth shows.
struct FlowCamera: Sendable {
    static let pitch = 0.90, fieldOfView = 0.50

    var aspect = 1.6
    var distance = 14.0
    var target = SIMD3<Double>(0, 0, 0)
    var yaw = 0.0
    var pitchOffset = 0.0

    var eye: SIMD3<Double> {
        let p = Self.pitch + pitchOffset
        return target + SIMD3(sin(yaw) * cos(p), sin(p), cos(yaw) * cos(p)) * distance
    }

    var basis: (right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>) {
        let forward = simd_normalize(target - eye)
        let right = simd_normalize(simd_cross(forward, SIMD3(0, 1, 0)))
        return (right, simd_cross(right, forward), forward)
    }

    /// Clip coordinates over w: x and y in -1...1, z the distance along the view.
    func project(_ world: SIMD3<Double>) -> SIMD3<Double> {
        let b = basis, d = world - eye, depth = max(simd_dot(d, b.forward), 0.01), f = 1 / tan(Self.fieldOfView / 2)
        return SIMD3(simd_dot(d, b.right) * f / aspect / depth, simd_dot(d, b.up) * f / depth, depth)
    }

    /// Where the plane lies under a point of the view (clip coordinates): what a pinch holds in place.
    func ground(at point: SIMD2<Double>) -> SIMD3<Double> {
        let b = basis, e = eye, f = tan(Self.fieldOfView / 2)
        let ray = b.forward + b.right * (point.x * aspect * f) + b.up * (point.y * f)
        return ray.y < -0.05 ? e - ray * (e.y / ray.y) : target
    }

    var matrix: simd_float4x4 {
        let b = basis, e = eye, f = 1 / tan(Self.fieldOfView / 2)
        let row0 = SIMD4(b.right * f / aspect, -simd_dot(b.right, e) * f / aspect)
        let row1 = SIMD4(b.up * f, -simd_dot(b.up, e) * f)
        let depth = SIMD4(b.forward, -simd_dot(b.forward, e))
        // No depth buffer: everything is painted back to front, so z only has to stay inside the clip volume.
        return simd_float4x4(rows: [SIMD4<Float>(row0), SIMD4<Float>(row1), SIMD4<Float>(depth * 0.5), SIMD4<Float>(depth)])
    }

    /// The distance and target that hold every point inside the margins, names included.
    mutating func fit(_ points: [SIMD3<Double>], aspect: Double, closest: Double = 6.5, fill: Double = 1) {
        self.aspect = aspect
        yaw = 0
        pitchOffset = 0
        target = .zero
        distance = 14
        guard !points.isEmpty else { return }
        for _ in 0..<14 {
            let shown = points.map(project)
            let minX = shown.map(\.x).min()!, maxX = shown.map(\.x).max()!
            let minY = shown.map(\.y).min()!, maxY = shown.map(\.y).max()!
            // Room for the names: sideways, and more below than above.
            let scale = max((maxX - minX) / (1.72 * fill), (maxY - minY) / (1.60 * fill), 0.25)
            distance = min(max(distance * (0.25 + 0.75 * scale), closest), 40)
            let half = distance * tan(Self.fieldOfView / 2)
            target.x += (minX + maxX) / 2 * half * aspect * 0.8
            target.z -= ((minY + maxY) / 2 - 0.07) * half / sin(Self.pitch) * 0.8
        }
    }

    /// After ``fit(_:aspect:closest:fill:)``: moves aside, and back as little as needed, until no node stands in the upper
    /// left `corner` (0 to 1 of the view's width and height), where the host writes. The realm is round and a corner is
    /// mostly empty, so this usually costs a small shift.
    mutating func clear(corner: SIMD2<Double>, of nodes: [(place: SIMD3<Double>, radius: Double)], fill: Double = 1) {
        guard corner.x > 0, corner.y > 0, !nodes.isEmpty else { return }
        let start = (distance: distance, target: target), f = 1 / tan(Self.fieldOfView / 2)
        let edge = SIMD2(-1 + 2 * corner.x, 1 - 2 * corner.y), side = 0.86 * fill
        let low = SIMD2(-side, -0.73 * fill), high = SIMD2(side, 0.87 * fill)
        /// Each node in the view, with how far its rings reach there.
        func shown() -> [(at: SIMD2<Double>, reach: SIMD2<Double>)] {
            nodes.map { node in
                let p = project(node.place), r = node.radius * 1.5 * f / p.z + 0.02
                return (SIMD2(p.x, p.y), SIMD2(r / aspect, r))
            }
        }
        /// How many stand in the corner or outside the margins once moved by `by`.
        func wrong(_ all: [(at: SIMD2<Double>, reach: SIMD2<Double>)], _ by: SIMD2<Double>, slack: Double = 0) -> Int {
            all.count { node in
                let p = node.at + by
                if p.x < low.x - slack || p.x > high.x + slack || p.y < low.y - slack || p.y > high.y + slack { return true }
                return p.x - node.reach.x < edge.x - slack && p.y + node.reach.y > edge.y + slack
            }
        }
        var best = (wrong: Int.max, distance: start.distance, target: start.target)
        for step in 0..<22 {
            distance = start.distance * (1 + 0.04 * Double(step))
            target = start.target
            let all = shown(), half = distance * tan(Self.fieldOfView / 2)
            // To the right and down, the shortest way first.
            var moves: [SIMD2<Double>] = []
            for x in 0...10 { for y in 0...10 { moves.append(SIMD2(Double(x) * 0.05, Double(y) * -0.05)) } }
            moves.sort { simd_length_squared($0) < simd_length_squared($1) }
            guard let move = moves.min(by: { wrong(all, $0) < wrong(all, $1) }) else { return }
            target = start.target - SIMD3(move.x * half * aspect, 0, -move.y * half / sin(Self.pitch))
            // Moving in the plane is not quite moving in the view: judged again where it really ends up.
            let left = wrong(shown(), .zero, slack: 0.02)
            if left < best.wrong { best = (left, distance, target) }
            if left == 0 { break }
        }
        (distance, target) = (best.distance, best.target)
    }
}
