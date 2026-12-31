import Foundation
import simd

/// The realm between two frames: places and colours ease towards what the scene says, and each flow's particles advance
/// by the time that passed. No GPU here, so its rules are tested in milliseconds.
struct FlowSimulation: Sendable {
    // MARK: What the GPU reads (float4 only, so Swift and Metal agree on the layout)

    struct NodeInstance { var place, color, params, extra: SIMD4<Float> }
    struct LinkInstance { var p0, p1, p2, p3, color, params: SIMD4<Float> }
    struct FlowInstance { var color, params, extra: SIMD4<Float> }
    /// A mark drawn like a node: what is wrong on a link, where its strand is cut.
    enum Mark: Float { case pause = 10, cross = 11 }
    enum ParticleStyle: Float { case comet = 0, bead = 1, helix = 2, held = 3 }

    struct NodeState: Sendable {
        var node: FlowNode
        var place: SIMD2<Double>
        var target: SIMD2<Double>
        var presence = 0.0
        var leaving = false
        var color: SIMD3<Float>
        var light = 0.0
        var activity = 0.0
        /// 0 to 1 once after coming back online: a light runs round the ring.
        var sweep = 1.0
    }

    struct LinkState: Sendable {
        var link: FlowLink
        var presence = 0.0
        var leaving = false
        var activity = 0.0
    }

    struct FlowKey: Hashable, Sendable { var link: String, activity: FlowLink.Activity }
    struct FlowState: Sendable {
        var phase: Double
        var underWay = 0.0
        var speed: Double
        var intensity = 0.0
        var target = 0.0
        var targetSpeed: Double
        var targetIntensity = 0.0
    }

    private(set) var scene = FlowScene()
    private(set) var layout = RealmLayout()
    private(set) var nodes: [String: NodeState] = [:]
    private(set) var links: [String: LinkState] = [:]
    private(set) var flows: [FlowKey: FlowState] = [:]
    private(set) var camera = FlowCamera()
    private(set) var time = 0.0
    /// How far each strand bows, by its two ends: where it hangs now, and where it is going.
    private var bows: [[String]: (now: Double, target: Double)] = [:]
    private var fitted = (distance: 0.0, target: SIMD3<Double>.zero)
    private var aspect = 1.6

    /// The nodes in drawing order (their first appearance), so equal scenes give equal frames.
    private var nodeOrder: [String] = []
    private var linkOrder: [String] = []

    // MARK: Input

    mutating func show(_ new: FlowScene) {
        guard new != scene else { return }
        let places = layout.positions
        scene = new
        layout.update(new)
        let ids = Set(new.nodes.map(\.id))
        var through: [String: Double] = [:]
        for link in new.links {
            through[link.from, default: 0] += link.bytesPerSecond
            through[link.to, default: 0] += link.bytesPerSecond
        }
        for node in new.nodes {
            let place = layout.positions[node.id] ?? .zero
            if var state = nodes[node.id] {
                if state.node.state == .offline, node.state != .offline, node.state != .unknown { state.sweep = 0 }
                state.node = node
                state.target = place
                state.leaving = false
                nodes[node.id] = state
            } else {
                nodes[node.id] = NodeState(node: node, place: place, target: place, color: FlowPalette.color(node.state))
                nodeOrder.append(node.id)
            }
            nodes[node.id]!.activity = max(nodes[node.id]!.activity, 0)
        }
        nodeThroughput = through
        for id in nodes.keys where !ids.contains(id) { nodes[id]!.leaving = true }

        let drawn = new.links.filter { ids.contains($0.from) && ids.contains($0.to) && $0.from != $0.to }
        let linkIDs = Set(drawn.map(\.id))
        for link in drawn {
            if var state = links[link.id] {
                if state.link.state != link.state { state.presence = 0 }
                state.link = link
                state.leaving = false
                links[link.id] = state
            } else {
                links[link.id] = LinkState(link: link)
                linkOrder.append(link.id)
            }
        }
        for id in links.keys where !linkIDs.contains(id) { links[id]!.leaving = true }

        let spans = Set(drawn.map { [$0.from, $0.to] } + new.nodes.compactMap { n in n.home.map { [$0, n.id] } })
        if layout.positions != places || !spans.isSubset(of: bows.keys) {
            // A strand that is fading out keeps its shape until it is gone.
            let leaving = Set(links.values.filter(\.leaving).map { [$0.link.from, $0.link.to] })
            bows = bows.filter { spans.contains($0.key) || leaving.contains($0.key) }
            for span in spans {
                let bow = clearBow(span[0], span[1], keeping: bows[span]?.target)
                bows[span] = (bows[span]?.now ?? bow, bow)
            }
        }

        for key in flows.keys { flows[key]!.target = 0 }
        for link in drawn where link.state == .connected {
            for (activity, rates) in Dictionary(grouping: link.flows, by: \.activity) {
                let rate = rates.reduce(0) { $0 + FlowRate.clean($1.bytesPerSecond) }
                guard rate > 0 else { continue }
                let length = simd_distance(layout.positions[link.from] ?? .zero, layout.positions[link.to] ?? .zero)
                let travel = FlowRate.travelTime(rate) * min(max(length / 1.5, 0.4), 2.2), speed = 1 / travel
                let key = FlowKey(link: link.id, activity: activity)
                var state = flows[key] ?? FlowState(phase: Self.hash(link.id + activity.words), speed: speed, targetSpeed: speed)
                // A bead is larger than a comet and stands for more; a mirror's two strands share the count.
                state.target = max(FlowRate.particlesUnderWay(rate, travelTime: travel) * (activity == .syncing ? 0.45 : activity == .mirroring ? 0.6 : 1), 1)
                state.targetSpeed = speed
                state.targetIntensity = FlowRate.intensity(rate)
                flows[key] = state
            }
        }
        refit()
    }

    private var nodeThroughput: [String: Double] = [:]

    mutating func setAspect(_ value: Double) {
        guard value > 0, abs(value - aspect) > 0.001 else { return }
        aspect = value
        refit()
        camera.aspect = value
        camera.distance = fitted.distance
        camera.target = fitted.target
    }

    private mutating func refit() {
        var probe = FlowCamera()
        // A plain scene is not blown up to fill the window, and a node that comes or goes barely moves the camera.
        probe.fit(nodes.values.filter { !$0.leaving }.map { Self.world($0.target, $0.node.kind) }, aspect: aspect)
        fitted = (probe.distance, probe.target)
        if time == 0 { (camera.distance, camera.target, camera.aspect) = (fitted.distance, fitted.target, aspect) }
    }

    // MARK: Time

    /// Something travels, or a change is still easing.
    var isMoving: Bool {
        !flows.isEmpty || links.values.contains { $0.presence < 0.99 || $0.leaving }
            || nodes.values.contains { $0.presence < 0.99 || $0.leaving || $0.sweep < 1 || simd_distance($0.place, $0.target) > 0.002 }
    }

    mutating func step(_ elapsed: Double) {
        // A pause is not caught up on: at most a few frames' worth passes at once.
        let dt = min(max(elapsed, 0), 0.1)
        time += dt
        ease(1 - exp(-dt / 0.28), dt: dt)
        for key in flows.keys {
            flows[key]!.phase = (flows[key]!.phase + flows[key]!.speed * dt).truncatingRemainder(dividingBy: 1)
        }
        camera.yaw = 0.050 * sin(time * 2 * .pi / 70)
        camera.pitchOffset = 0.016 * sin(time * 2 * .pi / 53)
    }

    /// Everything where the scene says, at once: the still frame. Time doesn't pass, so playing on from it is seamless.
    mutating func settle() {
        for id in nodes.keys { nodes[id]!.sweep = 1 }
        ease(1, dt: 0)
    }

    private mutating func ease(_ k: Double, dt: Double) {
        for id in nodeOrder {
            var s = nodes[id]!
            s.presence += ((s.leaving ? 0 : 1) - s.presence) * k
            s.place += (s.target - s.place) * k
            s.color += (FlowPalette.color(s.node.state) - s.color) * Float(k)
            let light: Double = switch s.node.state {
            case .healthy: 1
            case .idle: 0.55
            case .warning, .error: 0.95
            case .unknown: 0.25
            case .offline: 0
            }
            s.light += (light - s.light) * k
            s.activity += (FlowRate.intensity(nodeThroughput[id] ?? 0) - s.activity) * k
            s.sweep = min(s.sweep + dt / 0.62, 1)
            nodes[id] = s.leaving && s.presence < 0.01 ? nil : s
        }
        nodeOrder.removeAll { nodes[$0] == nil }
        for id in linkOrder {
            var s = links[id]!
            s.presence += ((s.leaving ? 0 : 1) - s.presence) * k
            s.activity += (FlowRate.intensity(s.link.bytesPerSecond) - s.activity) * k
            links[id] = (s.leaving && s.presence < 0.01) || nodes[s.link.from] == nil || nodes[s.link.to] == nil ? nil : s
        }
        linkOrder.removeAll { links[$0] == nil }
        for key in Array(flows.keys) {
            var s = flows[key]!
            // What ended goes quickly, and nothing runs on through a cut.
            let ending = s.target == 0, cut = links[key.link].map { $0.link.state != .connected } ?? true
            s.underWay += (s.target - s.underWay) * (ending ? 1 - pow(1 - k, 3) : k)
            s.speed += ((cut ? 0 : s.targetSpeed) - s.speed) * (cut ? 1 - pow(1 - k, 4) : k)
            s.intensity += (s.targetIntensity - s.intensity) * k
            flows[key] = links[key.link] == nil || (ending && s.underWay < 0.05) ? nil : s
        }
        for span in bows.keys { bows[span]!.now += (bows[span]!.target - bows[span]!.now) * k }
        camera.distance += (fitted.distance - camera.distance) * k
        camera.target += (fitted.target - camera.target) * k
        camera.aspect = aspect
    }

    // MARK: Output

    static func radius(_ kind: FlowNode.Kind) -> Double {
        switch kind {
        case .thisMac: 0.315
        case .server: 0.225
        case .vault: 0.125
        case .bucket: 0.135
        }
    }

    /// This Mac stands highest; what is stored sinks towards the mist.
    static func world(_ p: SIMD2<Double>, _ kind: FlowNode.Kind) -> SIMD3<Double> {
        let height = switch kind {
        case .thisMac: 0.24
        case .server: 0.12
        case .vault: 0.0
        case .bucket: -0.10
        }
        return SIMD3(p.x, height, p.y)
    }

    /// 0.90 to 1: a live node breathes over six seconds, a troubled one holds still, an offline one has no light.
    private func breath(_ s: NodeState) -> Double {
        guard s.node.state == .healthy || s.node.state == .idle else { return 1 }
        return 0.93 + 0.07 * sin(time * 2 * .pi / 6 + Self.hash(s.node.id) * 2 * .pi)
    }

    struct Instances {
        var nodes: [NodeInstance] = []
        /// The nodes `nodes` starts with, in the same order (marks follow them).
        var ids: [String] = []
        var links: [LinkInstance] = []
        var flows: [FlowInstance] = []
        /// Where a link's words go: its id, the middle of its arc, how present it is.
        var notes: [(link: FlowLink, place: SIMD3<Double>, ahead: SIMD3<Double>, presence: Double)] = []
    }

    func instances() -> Instances {
        var out = Instances()
        let ordered = nodeOrder.map { nodes[$0]! }.sorted { $0.place.y < $1.place.y }  // back to front
        for s in ordered {
            let place = Self.world(s.place, s.node.kind), present = Self.smooth(s.presence)
            let kind: Float = switch s.node.kind { case .thisMac: 0; case .server: 1; case .vault: 2; case .bucket: 3 }
            out.ids.append(s.node.id)
            out.nodes.append(NodeInstance(
                place: SIMD4(SIMD3<Float>(place), Float(Self.radius(s.node.kind) * (0.82 + 0.18 * present))),
                color: SIMD4(s.color, Float(s.light * breath(s))),
                params: SIMD4(kind, Float(s.node.state.rawValue), Float(s.activity), Float(Self.hash(s.node.id))),
                extra: SIMD4(Float(present), Float(s.sweep), 0, 0)))
        }
        var index: [String: Int] = [:]
        var marks: [NodeInstance] = []
        for id in linkOrder {
            let s = links[id]!
            guard let a = nodes[s.link.from], let b = nodes[s.link.to] else { continue }
            let curve = Self.curve(a, b, bow: bow(a.node.id, b.node.id))
            let present = Self.smooth(s.presence) * min(Self.smooth(a.presence), Self.smooth(b.presence))
            let color: SIMD3<Float> = switch s.link.state {
            case .connected: mix(FlowPalette.textFaint, FlowPalette.cyan, t: 0.55)
            case .stalled: FlowPalette.warning
            case .failing: FlowPalette.error
            case .down: FlowPalette.textFaint
            }
            index[id] = out.links.count
            out.links.append(LinkInstance(
                p0: SIMD4(SIMD3<Float>(curve.points.0), Float(curve.trim.0)), p1: SIMD4(SIMD3<Float>(curve.points.1), 0),
                p2: SIMD4(SIMD3<Float>(curve.points.2), Float(present)), p3: SIMD4(SIMD3<Float>(curve.points.3), Float(curve.trim.1)),
                color: SIMD4(color, Float(s.activity)), params: SIMD4(Float(s.link.state.rawValue), 0, 0, 0)))
            let middle = curve.at(0.5)
            if s.link.state == .stalled || s.link.state == .failing {
                marks.append(NodeInstance(
                    place: SIMD4(SIMD3<Float>(middle), 0.105), color: SIMD4(color, 1),
                    params: SIMD4((s.link.state == .stalled ? Mark.pause : .cross).rawValue, 0, 0, 0),
                    extra: SIMD4(Float(present), 1, 0, 0)))
                let beads = s.link.state == .stalled ? FlowRate.queuedBeads(waiting: s.link.waiting) : 0
                if beads > 0 {
                    out.flows.append(FlowInstance(
                        color: SIMD4(color, 0.5), params: SIMD4(0, Float(beads), 1, ParticleStyle.held.rawValue),
                        extra: SIMD4(Float(index[id]!), 0.02, 0, 1)))
                }
            }
            out.notes.append((s.link, middle, curve.at(0.54), present))
        }
        out.nodes += marks
        // The structure without a figure: a vault hangs on its home, unless a link already says more.
        let linked = Set(links.values.flatMap { [[$0.link.from, $0.link.to], [$0.link.to, $0.link.from]] })
        for s in ordered {
            guard let home = s.node.home, let h = nodes[home], !linked.contains([home, s.node.id]) else { continue }
            let curve = Self.curve(h, s, bow: bow(h.node.id, s.node.id)), off = s.node.state == .offline || h.node.state == .offline
            out.links.append(LinkInstance(
                p0: SIMD4(SIMD3<Float>(curve.points.0), Float(curve.trim.0)), p1: SIMD4(SIMD3<Float>(curve.points.1), 0),
                p2: SIMD4(SIMD3<Float>(curve.points.2), Float(Self.smooth(min(s.presence, h.presence)))),
                p3: SIMD4(SIMD3<Float>(curve.points.3), Float(curve.trim.1)),
                color: SIMD4(mix(FlowPalette.textFaint, FlowPalette.cyan, t: off ? 0 : 0.4), 0),
                params: SIMD4(off ? Float(FlowLink.State.down.rawValue) : 9, 0, 0, 0)))
        }
        for id in linkOrder {
            guard let i = index[id] else { continue }
            for activity in FlowLink.Activity.allCases {
                guard let f = flows[FlowKey(link: id, activity: activity)] else { continue }
                let style: ParticleStyle = switch activity {
                case .uploading, .downloading: .comet
                case .syncing: .bead
                case .mirroring: .helix
                }
                let directions: [Float] = switch activity {
                case .uploading, .mirroring: [1]
                case .downloading: [-1]
                case .syncing: [1, -1]
                }
                // Up and down on one link keep to their own side of it.
                let both = flows[FlowKey(link: id, activity: .uploading)] != nil && flows[FlowKey(link: id, activity: .downloading)] != nil
                let side: Float = both && style == .comet ? (activity == .uploading ? 1 : -1) : 0
                for direction in directions {
                    out.flows.append(FlowInstance(
                        color: SIMD4(FlowPalette.color(activity), Float(f.intensity)),
                        params: SIMD4(Float(f.phase), Float(f.underWay) / Float(directions.count), direction, style.rawValue),
                        extra: SIMD4(Float(i), Float(0.10 + 0.34 * f.intensity), side, 1)))
                }
            }
        }
        return out
    }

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
        curve(from: world(a.place, a.node.kind), to: world(b.place, b.node.kind), bow: bow, radii: (radius(a.node.kind), radius(b.node.kind)))
    }

    static func curve(from p0: SIMD3<Double>, to p3: SIMD3<Double>, bow: Double, radii: (Double, Double)) -> Curve {
        let along = p3 - p0, length = max(simd_length(along), 0.001)
        let rise = SIMD3(0, 0.16 * length + 0.06, 0) + SIMD3(-along.z, 0, along.x) * bow
        let p1 = p0 + along * 0.30 + rise, p2 = p0 + along * 0.70 + rise
        let start = 1.10 * radii.0 / (3 * simd_distance(p0, p1)), end = 1.10 * radii.1 / (3 * simd_distance(p2, p3))
        return Curve(points: (p0, p1, p2, p3), trim: (min(start, 0.4), 1 - min(end, 0.4)))
    }

    /// The bow that keeps a strand clear of every node and name it doesn't belong to; the gentlest one that does.
    private func clearBow(_ from: String, _ to: String, keeping current: Double?) -> Double {
        guard let a = nodes[from], let b = nodes[to] else { return 0 }
        let start = Self.world(a.target, a.node.kind), end = Self.world(b.target, b.node.kind)
        let others = nodes.values.filter { !$0.leaving && $0.node.id != from && $0.node.id != to }
        let spans = scene.links.compactMap { link -> (SIMD2<Double>, SIMD2<Double>)? in
            guard Set([link.from, link.to]).isDisjoint(with: [from, to]), let c = nodes[link.from], let d = nodes[link.to] else { return nil }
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

    /// How far the strand between two nodes bows now.
    func bow(_ from: String, _ to: String) -> Double { bows[[from, to]]?.now ?? 0 }

    /// Whether two segments cross.
    static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>) -> Bool {
        func side(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Double { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        return side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0
    }

    /// The node under a point (0 to 1, from the top left), for clicks.
    func node(at point: SIMD2<Double>) -> String? {
        var best: (id: String, distance: Double)?
        for id in nodeOrder {
            guard let s = nodes[id], !s.leaving else { continue }
            let c = camera.project(Self.world(s.place, s.node.kind))
            let d = SIMD2((point.x * 2 - 1 - c.x) * aspect, 1 - point.y * 2 - c.y)
            let reach = Self.radius(s.node.kind) / tan(FlowCamera.fieldOfView / 2) / c.z * 1.5
            if simd_length(d) < reach, simd_length(d) < best?.distance ?? .infinity { best = (id, simd_length(d)) }
        }
        return best?.id
    }

    static func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    /// 0 to 1, the same for the same text on every run (`Hasher` isn't).
    static func hash(_ text: String) -> Double {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { h = (h ^ UInt64(byte)) &* 0x100_0000_01b3 }
        h ^= h >> 32
        return Double((h &* 0x9E37_79B9_7F4A_7C15) >> 11) / Double(1 << 53)
    }
}
