import Foundation
import simd

/// How an event looks at each moment: a light that runs along its link and the flare where it lands, or a flare at a node.
/// Pure, from the event's age, so each is tested and can be rendered at any point.
extension FlowSimulation {
    /// One flare: a mark (what happened) and a ring that opens from it once.
    struct MomentInstance: Sendable {
        /// The middle, and the radius everything is measured in.
        var place: SIMD4<Float>
        /// w: how bright.
        var color: SIMD4<Float>
        /// x: the mark, y: the ring's shape, z: how far the ring has opened (0 to 1, below 0: no ring), w: how much of the mark there is.
        var params: SIMD4<Float>
        /// x: lit or standing back, y: where an arrowhead points (radians, 0 to the right), z: how far the mark has drawn itself,
        /// w: how far its light runs out on the floor (0 to 1, below 0: not).
        var extra: SIMD4<Float>
        /// Where the mark stands from the middle, in radii; z: its size there; w: 1 for the light itself, under way.
        var mark: SIMD4<Float>
    }
    enum MomentMark: Float { case none = 0, arrow, check, cross, pause, triangle, slash, plug }
    /// The ring's shape says the state again: closed, a triangle, broken in four, dotted, two halves.
    enum MomentRing: Float { case closed = 0, triangle, broken, dotted, halves }

    struct MomentStyle { var color: SIMD3<Float>, mark: MomentMark, ring: MomentRing }

    static func style(_ kind: FlowEvent.Kind) -> MomentStyle {
        switch kind {
        case .started: .init(color: FlowPalette.cyanLight, mark: .arrow, ring: .closed)
        case .finished: .init(color: FlowPalette.healthy, mark: .check, ring: .closed)
        case .failed: .init(color: FlowPalette.error, mark: .cross, ring: .broken)
        case .stalled: .init(color: FlowPalette.warning, mark: .pause, ring: .halves)
        case .warned: .init(color: FlowPalette.warning, mark: .triangle, ring: .triangle)
        case .alarmed: .init(color: FlowPalette.error, mark: .cross, ring: .broken)
        case .cleared: .init(color: FlowPalette.healthy, mark: .check, ring: .closed)
        case .lost: .init(color: FlowPalette.textFaint, mark: .slash, ring: .dotted)
        case .found: .init(color: FlowPalette.cyanLight, mark: .plug, ring: .closed)
        }
    }

    /// Seconds the light takes along its link, and how much of it it covers: what failed or stands still gets half way.
    static func journey(_ kind: FlowEvent.Kind) -> (seconds: Double, far: Double) {
        kind == .failed || kind == .stalled ? (0.70, 0.5) : (1.10, 1)
    }

    /// The light under way on a link, 0 to 1 from where it set off; stays at its end after it.
    static func travelled(_ kind: FlowEvent.Kind, age: Double) -> Double {
        let way = journey(kind)
        return smooth(age / way.seconds) * way.far
    }

    /// The light in each link's strand.
    func pulses() -> [FlowLink.ID: (color: SIMD4<Float>, place: SIMD4<Float>)] {
        var out: [FlowLink.ID: (color: SIMD4<Float>, place: SIMD4<Float>)] = [:]
        guard !events.isResting else { return out }
        for one in events.playing {
            guard case .link(let id) = one.event.place else { continue }
            let way = Self.journey(one.event.kind), at = Self.travelled(one.event.kind, age: one.age)
            let strength = Self.smooth(one.age / 0.10) * (1 - Self.smooth((one.age - way.seconds + 0.06) / 0.55))
            guard strength > 0.002 else { continue }
            out[id] = (SIMD4(Self.style(one.event.kind).color, Float(strength)),
                       SIMD4(Float(one.event.isInward ? 1 - at : at), one.event.isInward ? -1 : 1, 0.26, 0))
        }
        return out
    }

    func moments() -> [MomentInstance] { events.playing.flatMap(moments) }

    private func moments(_ one: FlowEventQueue.Playing) -> [MomentInstance] {
        let style = Self.style(one.event.kind), wide = 1 + 0.07 * Double(min(one.count - 1, 6)), resting = events.isResting
        switch one.event.place {
        case .node(let id):
            guard let s = nodes[id] else { return [] }
            return [flare(one.event.kind, style, at: s, age: one.age, length: FlowEventQueue.length(one.event), wide: wide, resting: resting)]
        case .link(let id):
            guard let link = links[id], let a = nodes[link.link.from], let b = nodes[link.link.to] else { return [] }
            let curve = Self.curve(a, b, bow: bow(a.node.id, b.node.id)), way = Self.journey(one.event.kind), inward = one.event.isInward
            let shown = Float(min(Self.smooth(a.shown), Self.smooth(b.shown)) * link.emphasis)
            func spot(_ t: Double) -> SIMD3<Double> { curve.at(curve.trim.0 + (curve.trim.1 - curve.trim.0) * (inward ? 1 - t : t)) }
            var out: [MomentInstance] = []
            let at = Self.travelled(one.event.kind, age: one.age), landed = one.age - way.seconds + 0.08
            if !resting, landed < 0 {
                // The light itself; what begins wears the arrowhead.
                let ahead = camera.project(spot(min(at + 0.04, 1))), before = camera.project(spot(max(at - 0.04, 0)))
                let heading = atan2(ahead.y - before.y, (ahead.x - before.x) * camera.aspect)
                let there = Self.smooth(one.age / 0.14) * Self.smooth(-landed / 0.10)
                out.append(MomentInstance(
                    place: SIMD4(SIMD3<Float>(spot(at)), 0.092), color: SIMD4(style.color, Float(there)),
                    params: SIMD4((one.event.kind == .started ? MomentMark.arrow : .none).rawValue, 0, -1, Float(there)),
                    extra: SIMD4(shown, Float(heading), 1, -1), mark: SIMD4(0, 0, 1.25, 1)))
            }
            guard resting || landed >= 0 else { return out }
            if way.far < 1 {
                // At the cut, where the link's own mark comes.
                let open = resting ? 0.04 : min(landed / 1.1, 1)
                out.append(MomentInstance(
                    place: SIMD4(SIMD3<Float>(spot(way.far)), 0.13), color: SIMD4(style.color, Float(resting ? 0.8 : 1 - Self.smooth(open))),
                    params: SIMD4(0, style.ring.rawValue, Float(open), 0), extra: SIMD4(shown, 0, 1, resting ? -1 : Float(open)), mark: .zero))
            } else {
                let end = inward ? a : b
                // A beginning needs no mark where it lands: what moves from now on says it.
                var flare = flare(one.event.kind, style, at: end, age: max(landed, 0), length: FlowEventQueue.length(one.event) - way.seconds, wide: wide, resting: resting)
                if one.event.kind == .started {
                    flare.params.w = resting ? 1 : 0
                    flare.color.w *= resting ? 1 : 0.55
                    let from = camera.project(spot(0.9)), to = camera.project(spot(1))
                    flare.extra.y = Float(atan2(to.y - from.y, (to.x - from.x) * camera.aspect))
                }
                out.append(flare)
            }
            return out
        }
    }

    /// At a node: the ring opens from its rim (or closes in on it, when a server is back), the mark stands by its shoulder.
    private func flare(_ kind: FlowEvent.Kind, _ style: MomentStyle, at s: NodeState, age: Double, length: Double, wide: Double, resting: Bool) -> MomentInstance {
        let part = min(age / length, 1), open = min(age / (length * 0.72), 1), eased = 1 - pow(1 - open, 2.4)
        let mark = resting ? 1 : Self.smooth(age / 0.16) * (1 - Self.smooth((part - 0.72) / 0.28))
        // What needs attention stands where its badge will, the rest on the other side.
        let right = kind == .warned || kind == .alarmed || kind == .failed || kind == .stalled
        let small = s.node.kind == .vault || s.node.kind == .bucket, off: Float = small ? 0.98 : 0.84
        let settled = resting ? 1 : Self.smooth(age / 0.34), size = (small ? 0.60 : 0.38) * (1.9 - 0.9 * settled)
        return MomentInstance(
            place: SIMD4(SIMD3<Float>(s.world), Float(s.radius * wide)),
            color: SIMD4(style.color, Float(resting ? 1 : 1 - Self.smooth((part - 0.55) / 0.45))),
            params: SIMD4(style.mark.rawValue, style.ring.rawValue, resting ? -1 : Float(kind == .found ? 1 - eased : eased), Float(mark)),
            extra: SIMD4(Float(Self.smooth(s.shown) * s.emphasis), 0, resting ? 1 : Float(Self.smooth((age - 0.10) / 0.36)), resting ? -1 : Float(eased)),
            mark: SIMD4(right ? off : -off, off, Float(size), 0))
    }
}
