import Foundation
import simd

/// Where a server's own things stand while the camera is with it: the vaults in an open fan on its outer side, each
/// bucket behind the vaults it holds, and on the inner side what the server is linked to (this Mac, a mirror's other
/// end). The fan opens sideways whatever the server's place in the realm, because names run sideways.
enum FocusLayout {
    static let vaultRadius = 1.12, bucketRadius = 2.02, contextRadius = 1.34

    /// Places for everything that belongs to `id`; who isn't in it is out of view until the camera flies back.
    static func places(_ scene: FlowScene, on id: FlowNode.ID, from base: [FlowNode.ID: SIMD2<Double>]) -> [FlowNode.ID: SIMD2<Double>] {
        guard let center = base[id], scene.nodes.contains(where: { $0.id == id }) else { return [:] }
        let related = scene.related(to: id)
        func bearing(_ node: FlowNode) -> SIMD2<Double> { (base[node.id] ?? center) - center }

        let vaults = scene.nodes.filter { $0.kind == .vault && $0.home == id }
        let sideways = vaults.map { bearing($0).x }.reduce(0, +)
        let outward = (simd_length(center) > 0.2 ? center.x : sideways) < 0 ? -1.0 : 1.0
        /// `angle` 0 points outward, positive towards the viewer.
        func place(_ angle: Double, _ radius: Double) -> SIMD2<Double> {
            center + SIMD2(cos(angle) * outward, sin(angle)) * radius * RealmLayout.stretch
        }

        var out = [id: center], angles: [FlowNode.ID: Double] = [:]
        // In the order they stood in, from the back to the front, so nothing crosses on the way.
        let fan = vaults.enumerated().sorted { (bearing($0.element).y, $0.offset) < (bearing($1.element).y, $1.offset) }.map(\.element)
        let rows = fan.count > 7 ? 2 : 1
        let step = min(rows == 2 ? 0.27 : 0.48, 2.5 / Double(max(fan.count - 1, 1)))
        for (i, vault) in fan.enumerated() {
            let angle = (Double(i) - Double(fan.count - 1) / 2) * step
            angles[vault.id] = angle
            // Many vaults stand in two rows, and the fan widens with them.
            let radius = vaultRadius + (rows == 2 ? 0.10 + Double(max(fan.count - 9, 0)) * 0.10 + (i % 2 == 1 ? 0.52 : 0) : 0)
            out[vault.id] = place(angle, radius)
        }

        let buckets = scene.nodes.filter { $0.kind == .bucket && related.contains($0.id) }
        var behind = buckets.map { bucket -> (id: FlowNode.ID, angle: Double) in
            let its = scene.links.compactMap { $0.from == bucket.id ? angles[$0.to] : $0.to == bucket.id ? angles[$0.from] : nil }
            return (bucket.id, its.isEmpty ? 0 : its.reduce(0, +) / Double(its.count))
        }.sorted { ($0.angle, $0.id) < ($1.angle, $1.id) }
        spread(&behind, apart: 0.36)
        let reach = bucketRadius + (rows == 2 ? 0.62 + Double(max(fan.count - 9, 0)) * 0.10 : 0)
        for bucket in behind { out[bucket.id] = place(bucket.angle, reach) }

        let context = scene.nodes.filter { related.contains($0.id) && $0.kind != .bucket && $0.id != id && $0.home != id && $0.kind != .vault }
            .sorted { (bearing($0).y, $0.id) < (bearing($1).y, $1.id) }
        for (i, node) in context.enumerated() {
            let angle = .pi - (Double(i) - Double(context.count - 1) / 2) * 0.72
            out[node.id] = place(angle, contextRadius)
        }
        return out
    }

    /// Moves sorted angles apart until neighbours are at least `apart`, around where they were.
    static func spread(_ items: inout [(id: FlowNode.ID, angle: Double)], apart: Double) {
        for _ in 0..<40 {
            for i in items.indices.dropFirst() {
                let short = apart - (items[i].angle - items[i - 1].angle)
                if short > 1e-6 { items[i - 1].angle -= short / 2; items[i].angle += short / 2 }
            }
        }
    }
}
