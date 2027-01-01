import Foundation
import simd

/// Where everything stands: a flat realm around this Mac, seen from above at an angle. Servers stand on an inner ring,
/// their vaults fan out behind them, and each bucket stands behind the vaults it holds.
///
/// It remembers. A node keeps its place while others come and go: a newcomer takes the widest free gap and only nudges
/// what it would touch. When a vault leaves, the ones beside it on the same server close up a little; if it comes back it
/// takes its old place and they make room again. So does a server or a bucket, in this run of the app or the next one
/// (``Memory``): most arrive only once their server has answered. The first placement gives each server room in proportion to its
/// vaults. No randomness: the same scenes in the same order give the same picture.
struct RealmLayout: Sendable {
    /// Plane coordinates by node id, this Mac at the origin; x to the right, y towards the viewer.
    private(set) var positions: [String: SIMD2<Double>] = [:]
    /// Where everything stands before gaps are closed.
    private var base: [String: SIMD2<Double>] = [:]
    /// Vaults that left while their server stayed: the gaps, and the places to come back to.
    private var gaps: [Gap] = []
    /// Where servers and buckets stood that are gone now.
    private var left: [Gap] = []
    private var homes: [String: String] = [:]

    fileprivate struct Gap: Sendable, Equatable, Codable { var id: String, home: String, place: SIMD2<Double> }

    /// All of it that outlives the app.
    struct Memory: Sendable, Equatable, Codable {
        fileprivate var base: [String: SIMD2<Double>]
        fileprivate var gaps: [Gap]
        fileprivate var left: [Gap]
        fileprivate var homes: [String: String]
    }

    var memory: Memory { Memory(base: base, gaps: gaps, left: left, homes: homes) }

    init() {}

    init(_ memory: Memory) {
        let places = memory.base.values + (memory.gaps + memory.left).map(\.place)
        // A damaged memory is none: the realm is laid out anew.
        guard places.allSatisfy({ $0.x.isFinite && $0.y.isFinite && simd_length($0) < 40 }) else { return }
        (base, gaps, left, homes) = (memory.base, memory.gaps, memory.left, memory.homes)
        positions = base
    }

    static let stretch = SIMD2<Double>(1.42, 1)
    static let serverRadius = 1.08
    static let vaultRadius = 1.92
    static let bucketRadius = 2.80
    /// This Mac's own vaults: outside the ring of servers, so links between servers pass inside them.
    static let ownRadius = 1.58
    /// The angle the first server is centred on, in plane coordinates: upper left, so reading starts there.
    static let firstAngle = -Double.pi * 0.80

    mutating func update(_ scene: FlowScene) {
        let ids = Set(scene.nodes.map(\.id))
        for (id, home) in homes.sorted(by: { $0.key < $1.key }) where !ids.contains(id) && ids.contains(home) {
            if let place = base[id] { gaps.append(Gap(id: id, home: home, place: place)) }
        }
        gaps = Array(gaps.filter { ids.contains($0.home) }.suffix(64))
        // A server takes its vaults along, and brings them back.
        for (id, place) in base.sorted(by: { $0.key < $1.key }) where !ids.contains(id) && place != .zero {
            guard homes[id].map({ !ids.contains($0) }) ?? true else { continue }
            left.append(Gap(id: id, home: homes[id] ?? "", place: place))
        }
        left = Array(left.suffix(128))
        base = base.filter { ids.contains($0.key) }
        for gone in left where ids.contains(gone.id) && base[gone.id] == nil {
            if base.values.allSatisfy({ simd_distance($0, gone.place) > Self.clearance(.vault) }) { base[gone.id] = gone.place }
        }
        // A vault whose server is back before it waits for it as a gap.
        for gone in left where !ids.contains(gone.id) && ids.contains(gone.home) { gaps.append(gone) }
        left.removeAll { ids.contains($0.id) || ids.contains($0.home) }
        for gap in gaps where ids.contains(gap.id) && base[gap.id] == nil {
            if base.values.allSatisfy({ simd_distance($0, gap.place) > Self.clearance(.vault) }) { base[gap.id] = gap.place }
        }
        gaps.removeAll { ids.contains($0.id) }
        homes = Dictionary(scene.nodes.compactMap { n in n.kind == .vault ? n.home.map { (n.id, $0) } : nil }, uniquingKeysWith: { a, _ in a })
        // Nothing to hold on to: lay the realm out as a whole.
        let settled = Set(base.keys)
        let servers = scene.nodes.filter { $0.kind == .server }
        for mac in scene.nodes where mac.kind == .thisMac && base[mac.id] == nil {
            base[mac.id] = .zero
        }

        // The things that stand around this Mac: servers, and this Mac's own vaults as one group.
        let macIDs = Set(scene.nodes.filter { $0.kind == .thisMac }.map(\.id)), serverIDs = Set(servers.map(\.id))
        let vaults = scene.nodes.filter { $0.kind == .vault }
        let own = vaults.filter { $0.home.map { !serverIDs.contains($0) } ?? true }
        var groups: [(server: FlowNode?, vaults: [FlowNode])] = servers.map { server in
            (server, vaults.filter { $0.home == server.id })
        }
        if !own.isEmpty { groups.append((nil, own)) }

        let fresh = settled.subtracting(macIDs).isEmpty
        if fresh { placeAll(groups) } else { placeNewcomers(groups) }
        placeBuckets(scene, settled: settled)
        // Only a newcomer unsettles anything. Settling again on every new figure would let the realm creep.
        if base.keys.contains(where: { !settled.contains($0) }) { relax(scene, settled: fresh ? [] : settled) }
        closeGaps(scene)
    }

    /// The neighbours of a vault that left lean into its place, the nearest most, as far as nobody touches anybody.
    private mutating func closeGaps(_ scene: FlowScene) {
        positions = base
        guard !gaps.isEmpty else { return }
        let kinds = Dictionary(scene.nodes.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
        for vault in scene.nodes where vault.kind == .vault {
            guard let place = base[vault.id] else { continue }
            var lean = SIMD2<Double>.zero
            for gap in gaps where gap.home == vault.home {
                let way = gap.place - place
                lean += way * 0.42 * exp(-max(simd_length(way) - 0.5, 0) * 1.2)
            }
            let far = simd_length(lean)
            guard far > 0.01 else { continue }
            lean *= min(1, Self.largestLean / far)
            for part in [1, 0.7, 0.4] {
                let p = place + lean * part
                let isClear = positions.allSatisfy { id, other in
                    id == vault.id || simd_distance(other, p) >= min(Self.clearance(.vault) + Self.clearance(kinds[id] ?? .vault), simd_distance(other, place))
                }
                if isClear { positions[vault.id] = p; break }
            }
        }
    }

    static let largestLean = 0.34

    // MARK: Placing

    private mutating func placeAll(_ groups: [(server: FlowNode?, vaults: [FlowNode])]) {
        guard !groups.isEmpty else { return }
        let weights = groups.map { 1.0 + 0.62 * Double($0.vaults.count) }
        let total = weights.reduce(0, +)
        // A lone server doesn't fan its vaults all the way round.
        let sweep = groups.count == 1 ? Double.pi * 1.1 : 2 * Double.pi
        var angle = Self.firstAngle - sweep * weights[0] / total / 2
        if groups.count == 1 { angle = -Double.pi / 2 - sweep / 2 }
        for (group, weight) in zip(groups, weights) {
            let width = sweep * weight / total, center = angle + width / 2
            if let server = group.server { base[server.id] = Self.point(center, Self.serverRadius) }
            let radius = group.server == nil ? Self.ownRadius : Self.vaultRadius
            for (i, vault) in group.vaults.enumerated() {
                base[vault.id] = Self.fan(i, of: group.vaults.count, center: center, width: width, radius: radius)
            }
            angle += width
        }
    }

    private static func fan(_ i: Int, of count: Int, center: Double, width: Double, radius: Double) -> SIMD2<Double> {
        let spread = min(width * 0.82, 0.42 * Double(max(count - 1, 0)))
        let step = count > 1 ? spread / Double(count - 1) : 0
        // Every other vault steps back when they stand close, so names have room.
        let stagger = count > 3 && i % 2 == 1 ? 0.36 : 0
        return point(center - spread / 2 + step * Double(i), radius + stagger)
    }

    private mutating func placeNewcomers(_ groups: [(server: FlowNode?, vaults: [FlowNode])]) {
        for group in groups {
            if let server = group.server, base[server.id] == nil {
                let taken = groups.flatMap { [$0.server].compactMap { $0 } + $0.vaults }.compactMap { base[$0.id].map(Self.angle) }
                base[server.id] = Self.point(Self.widestGap(taken), Self.serverRadius)
            }
            let center = group.server.flatMap { base[$0.id].map(Self.angle) }
            for vault in group.vaults where base[vault.id] == nil {
                let siblings = group.vaults.compactMap { base[$0.id] }
                let radius = group.server == nil ? Self.ownRadius : Self.vaultRadius
                let around = center ?? siblings.first.map(Self.angle) ?? Self.widestGap(base.values.filter { $0 != .zero }.map(Self.angle))
                // Of the free spots around its server, the one with the most room, close ones first.
                var best = Self.point(around, radius), bestScore = -Double.infinity
                for ring in 0..<2 {
                    for step in -10...10 {
                        let p = Self.point(around + Double(step) * 0.13, radius + Double(ring) * 0.36)
                        let room = base.values.map { simd_distance($0, p) }.min() ?? 9
                        let score = min(room, 0.75) - abs(Double(step)) * 0.018 - Double(ring) * 0.05
                        if score > bestScore { (best, bestScore) = (p, score) }
                    }
                }
                base[vault.id] = best
            }
        }
    }

    private mutating func placeBuckets(_ scene: FlowScene, settled: Set<String>) {
        let buckets = scene.nodes.filter { $0.kind == .bucket && !settled.contains($0.id) }
        guard !buckets.isEmpty else { return }
        for bucket in buckets {
            let behind = scene.links.compactMap { link -> SIMD2<Double>? in
                guard link.from == bucket.id || link.to == bucket.id else { return nil }
                return base[link.from == bucket.id ? link.to : link.from]
            }
            let sum = behind.reduce(SIMD2<Double>.zero) { $0 + Self.unit($1) }
            let angle = simd_length(sum) > 0.05 ? atan2(sum.y, sum.x)
                : Self.widestGap(base.values.filter { $0 != .zero }.map(Self.angle))
            // One that several vaults share stands a little further out, clear of the buckets between them.
            base[bucket.id] = Self.point(angle, Self.bucketRadius + (behind.count > 1 ? 0.38 : 0))
        }
    }

    // MARK: Settling

    /// The room each kind needs around it, its name included.
    static func clearance(_ kind: FlowNode.Kind) -> Double {
        switch kind {
        case .thisMac: 0.62
        case .server: 0.50
        case .vault: 0.33
        case .bucket: 0.40
        }
    }

    /// Pushes apart what overlaps. Newcomers give way; what already stood there barely moves; this Mac never does.
    private mutating func relax(_ scene: FlowScene, settled: Set<String>) {
        let nodes = scene.nodes.filter { base[$0.id] != nil }
        guard nodes.count > 1 else { return }
        var p = nodes.map { base[$0.id]! }
        let home = p
        let mobility: [Double] = nodes.map { $0.kind == .thisMac ? 0 : settled.contains($0.id) ? 0.06 : 1 }
        let index = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.id, $0) })
        let strands = scene.links.compactMap { link in index[link.from].flatMap { a in index[link.to].map { (a, $0) } } }
        let pairs = Set(strands.flatMap { [[$0.0, $0.1], [$0.1, $0.0]] })
        for _ in 0..<90 {
            var moved = 0.0
            for i in p.indices {
                for j in p.indices where j > i {
                    let share = mobility[i] + mobility[j]
                    guard share > 0 else { continue }
                    // Names run sideways, so neighbours need more room beside than below.
                    let delta = (p[j] - p[i]) * SIMD2(0.78, 0.80)
                    // A bucket keeps enough of its link in sight for what travels on it, or stops there.
                    let linked = (nodes[i].kind == .bucket || nodes[j].kind == .bucket) && pairs.contains([i, j])
                    let need = max(Self.clearance(nodes[i].kind) + Self.clearance(nodes[j].kind), linked ? 1.0 : 0)
                    let distance = simd_length(delta)
                    guard distance < need else { continue }
                    let direction = distance > 1e-6 ? delta / distance : Self.unit(Double(i * 7 + j) * 2.399963)
                    let push = direction * (need - distance) * 0.5
                    p[i] -= push * (mobility[i] / share)
                    p[j] += push * (mobility[j] / share)
                    moved += need - distance
                }
            }
            // Nothing stands on a link between two others.
            for (a, b) in strands {
                for i in p.indices where i != a && i != b && mobility[i] > 0 {
                    // The node with the name under it, not the node alone.
                    let middle = p[i] + SIMD2(0, 0.13)
                    let along = p[b] - p[a], t = simd_dot(middle - p[a], along) / max(simd_length_squared(along), 1e-6)
                    guard t > 0, t < 1 else { continue }
                    let away = middle - (p[a] + along * t), distance = simd_length(away)
                    let need = 0.44
                    guard distance < need else { continue }
                    let direction = distance > 1e-6 ? away / distance : SIMD2(-along.y, along.x) / max(simd_length(along), 1e-6)
                    p[i] += direction * (need - distance) * 0.35 * mobility[i]
                }
            }
            // A light pull back, so nothing wanders off from what it belongs to.
            for i in p.indices where mobility[i] > 0 { p[i] += (home[i] - p[i]) * 0.02 }
            if moved < 0.002 { break }
        }
        for (node, point) in zip(nodes, p) { base[node.id] = point }
    }

    // MARK: Geometry

    static func point(_ angle: Double, _ radius: Double) -> SIMD2<Double> { SIMD2(cos(angle), sin(angle)) * radius * stretch }
    static func angle(_ p: SIMD2<Double>) -> Double { atan2(p.y / stretch.y, p.x / stretch.x) }
    private static func unit(_ p: SIMD2<Double>) -> SIMD2<Double> { let a = angle(p); return SIMD2(cos(a), sin(a)) }
    private static func unit(_ angle: Double) -> SIMD2<Double> { SIMD2(cos(angle), sin(angle)) }

    /// The middle of the widest gap between angles.
    static func widestGap(_ angles: [Double]) -> Double {
        let sorted = angles.sorted()
        guard let first = sorted.first else { return firstAngle }
        var best = (width: 0.0, middle: firstAngle)
        for (i, a) in sorted.enumerated() {
            let next = i + 1 < sorted.count ? sorted[i + 1] : first + 2 * .pi
            if next - a > best.width + 1e-9 { best = (next - a, (a + next) / 2) }
        }
        return remainder(best.middle, 2 * .pi)
    }
}
