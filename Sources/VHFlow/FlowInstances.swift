import Foundation
import simd

/// What the GPU reads each frame (float4 only, so Swift and Metal agree on the layout).
extension FlowSimulation {
    struct NodeInstance {
        var place, color, params: SIMD4<Float>
        /// x: how much of it shows, y: the sweep, z: selected, w: assembled.
        var extra: SIMD4<Float>
        /// x: lit or receding, y: let go, z: where its ring starts to draw (turns from the top), w: under the pointer.
        var more: SIMD4<Float>
    }
    struct LinkInstance {
        var p0, p1, p2, p3, color: SIMD4<Float>
        /// x: state, y: how far it has grown (negative: from its far end), z: 0 to 1 since its state changed.
        var params: SIMD4<Float>
        /// Its colour before that, w: the state it had.
        var was: SIMD4<Float>
        /// What runs through it once: its colour and how bright it is, then where it is (0 to 1), which way it goes, how long its
        /// wake is, and how used the strand is.
        var pulse = SIMD4<Float>.zero, pulseAt = SIMD4<Float>(0, 1, 0.2, 0)
        /// What streams in it: how far it has come each way (0 to 1, round and round), and how much there is of it.
        var stream = SIMD4<Float>.zero
    }
    /// `extra.w`: how many fine particles go with the comets.
    struct FlowInstance { var color, params, extra: SIMD4<Float> }
    /// A mark drawn like a node: what is wrong on a link, where its strand is cut.
    enum Mark: Float { case pause = 10, cross = 11 }
    enum ParticleStyle: Float { case comet = 0, bead = 1, helix = 2, held = 3 }

    struct Instances {
        var nodes: [NodeInstance] = []
        /// The nodes `nodes` starts with, in the same order (marks follow them).
        var ids: [String] = []
        var links: [LinkInstance] = []
        var flows: [FlowInstance] = []
        /// Where a link's words go: along its curve, and how present it is.
        var notes: [(link: FlowLink, curve: Curve, presence: Double)] = []
        var moments: [MomentInstance] = []
        /// The strands without a link: a vault on its home.
        var ties: [Curve] = []
    }

    /// 0.90 to 1: a live node breathes over six seconds, a troubled one holds still, an offline one has no light.
    private func breath(_ s: NodeState) -> Double {
        guard s.node.state == .healthy || s.node.state == .idle else { return 1 }
        return 0.93 + 0.07 * sin(time * 2 * .pi / 6 + Self.hash(s.node.id) * 2 * .pi)
    }

    /// How far a strand has grown, and from which end: from what was there first, back to what stays.
    private func growth(_ a: NodeState, _ b: NodeState, age: Double, release: Double) -> Double {
        let rank: (NodeState) -> Int = { switch $0.node.kind { case .thisMac: 0; case .server: 1; case .vault: 2; case .bucket: 3 } }
        let fromFar = a.leaving != b.leaving ? a.leaving : abs(a.age - b.age) > 0.01 ? b.age > a.age : rank(b) < rank(a)
        return max(Self.smooth(age / Self.growing) * (1 - Self.smooth(release * 1.5)), 1e-4) * (fromFar ? -1 : 1)
    }

    static func color(_ state: FlowLink.State) -> SIMD3<Float> {
        switch state {
        case .connected: mix(FlowPalette.textFaint, FlowPalette.cyan, t: 0.55)
        case .stalled: FlowPalette.warning
        case .failing: FlowPalette.error
        case .down: FlowPalette.textFaint
        }
    }

    func instances() -> Instances {
        var out = Instances()
        let ordered = nodeOrder.map { nodes[$0]! }.sorted { $0.place.y < $1.place.y }  // back to front
        var start: [String: Double] = [:]  // where the strand lands on a newcomer's ring
        for s in ordered where s.age < Self.assembling {
            let parent = s.node.home ?? links.values.first { $0.link.from == s.node.id || $0.link.to == s.node.id }
                .map { $0.link.from == s.node.id ? $0.link.to : $0.link.from }
            guard let p = parent.flatMap({ nodes[$0] }) else { continue }
            let d = p.place - s.place
            start[s.node.id] = atan2(d.x, -d.y * sin(FlowCamera.pitch)) / (2 * .pi) + 0.5
        }
        for s in ordered where s.shown > 0.004 {
            let kind: Float = switch s.node.kind { case .thisMac: 0; case .server: 1; case .vault: 2; case .bucket: 3 }
            out.ids.append(s.node.id)
            out.nodes.append(NodeInstance(
                place: SIMD4(SIMD3<Float>(s.world), Float(s.radius)),
                color: SIMD4(s.color, Float(s.light * breath(s))),
                params: SIMD4(kind, Float(s.node.state.rawValue), Float(s.activity), Float(Self.hash(s.node.id))),
                extra: SIMD4(Float(Self.smooth(s.shown)), Float(s.sweep), Float(s.chosen), Float(s.assembly)),
                more: SIMD4(Float(s.emphasis), Float(s.release), Float(start[s.node.id] ?? 0.5), Float(s.lift))))
        }
        let passing = pulses()
        var index: [String: Int] = [:]
        var marks: [NodeInstance] = []
        for id in linkOrder {
            let s = links[id]!
            guard let a = nodes[s.link.from], let b = nodes[s.link.to] else { continue }
            let shown = min(Self.smooth(a.shown), Self.smooth(b.shown), Self.smooth(s.shown)), lit = Float(shown * s.emphasis)
            guard shown > 0.004 else { continue }
            let curve = Self.curve(a, b, bow: bow(a.node.id, b.node.id))
            let grown = growth(a, b, age: s.age, release: s.release)
            let color = Self.color(s.link.state)
            index[id] = out.links.count
            out.links.append(LinkInstance(
                p0: SIMD4(SIMD3<Float>(curve.points.0), Float(curve.trim.0)), p1: SIMD4(SIMD3<Float>(curve.points.1), 0),
                p2: SIMD4(SIMD3<Float>(curve.points.2), lit), p3: SIMD4(SIMD3<Float>(curve.points.3), Float(curve.trim.1)),
                color: SIMD4(color, Float(s.activity)),
                params: SIMD4(Float(s.link.state.rawValue), Float(grown), Float(s.change), 0),
                was: SIMD4(Self.color(s.former), Float(s.former.rawValue)),
                pulse: passing[id]?.color ?? .zero,
                pulseAt: passing[id]?.place ?? SIMD4(0, 1, 0.2, 0), stream: stream(id)))
            out.links[out.links.count - 1].pulseAt.w = Float(s.link.state == .connected ? FlowRate.wear(s.link.carried) : 0)
            // The mark comes with the cut, and lets go when the strand grows together.
            let isCut = s.link.state == .stalled || s.link.state == .failing, wasCut = s.former == .stalled || s.former == .failing
            if isCut || (wasCut && s.change < 0.5) {
                let state = isCut ? s.link.state : s.former
                let there = isCut ? (wasCut ? 1 : Self.smooth(s.change * 2.2)) : 1 - Self.smooth(s.change * 2.6)
                marks.append(NodeInstance(
                    place: SIMD4(SIMD3<Float>(curve.at(0.5)), Float(0.105 * (isCut ? 0.8 + 0.2 * there : 1.35 - 0.35 * there))),
                    color: SIMD4(Self.color(state), 1), params: SIMD4((state == .stalled ? Mark.pause : .cross).rawValue, 0, 0, 0),
                    extra: SIMD4(Float(shown * there * (abs(grown) > 0.5 ? 1 : 0)), 1, 0, 1), more: SIMD4(Float(s.emphasis), Float(s.release), 0, 0)))
            }
            let beads = s.link.state == .stalled ? FlowRate.queuedBeads(waiting: s.link.waiting) : 0
            if beads > 0 {
                out.flows.append(FlowInstance(
                    color: SIMD4(color, 0.5), params: SIMD4(0, Float(beads) * Float(Self.smooth(s.change * 1.5)), 1, ParticleStyle.held.rawValue),
                    extra: SIMD4(Float(index[id]!), 0.02, 0, 0)))
            }
            out.notes.append((s.link, curve, shown * Self.smooth((s.age / Self.growing - 0.6) * 2.5) * (1 - Self.smooth(s.release * 2.5)) * (0.35 + 0.65 * s.emphasis)))
        }
        out.nodes += marks
        // The structure without a figure: a vault hangs on its home, unless a link already says more.
        let linked = Set(links.values.flatMap { [[$0.link.from, $0.link.to], [$0.link.to, $0.link.from]] })
        for s in ordered {
            guard let home = s.node.home, let h = nodes[home], !linked.contains([home, s.node.id]) else { continue }
            let shown = min(Self.smooth(s.shown), Self.smooth(h.shown))
            guard shown > 0.004 else { continue }
            let curve = Self.curve(h, s, bow: bow(h.node.id, s.node.id)), off = s.node.state == .offline || h.node.state == .offline
            let tone = SIMD4(mix(FlowPalette.textFaint, FlowPalette.cyan, t: off ? 0 : 0.4), 0)
            out.ties.append(curve)
            out.links.append(LinkInstance(
                p0: SIMD4(SIMD3<Float>(curve.points.0), Float(curve.trim.0)), p1: SIMD4(SIMD3<Float>(curve.points.1), 0),
                p2: SIMD4(SIMD3<Float>(curve.points.2), Float(shown * min(s.emphasis, h.emphasis))),
                p3: SIMD4(SIMD3<Float>(curve.points.3), Float(curve.trim.1)), color: tone,
                params: SIMD4(off ? Float(FlowLink.State.down.rawValue) : 9,
                              Float(growth(h, s, age: s.age, release: max(s.release, h.release))), 1, 0),
                was: tone))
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
                // A short link has room for fewer fine ones.
                let span = out.links[i].p3 - out.links[i].p0, reach = Double(simd_length(SIMD3(span.x, span.y, span.z)))
                let dust = FlowRate.dustUnderWay(f.underWay / Double(directions.count)) * (activity == .mirroring ? 0.5 : 1) * min(max(reach / 2, 0.3), 1)
                for direction in directions {
                    out.flows.append(FlowInstance(
                        color: SIMD4(FlowPalette.color(activity), Float(f.intensity)),
                        params: SIMD4(Float(f.phase), Float(f.underWay) / Float(directions.count), direction, style.rawValue),
                        extra: SIMD4(Float(i), Float(0.10 + 0.34 * f.intensity), side, Float(dust))))
                }
            }
        }
        out.moments = moments()
        return out
    }

    private func stream(_ link: FlowLink.ID) -> SIMD4<Float> {
        var out = SIMD4<Float>.zero
        for activity in FlowLink.Activity.allCases {
            guard let f = flows[FlowKey(link: link, activity: activity)] else { continue }
            let much = Float(f.intensity * min(f.underWay, 1))
            if activity != .downloading, much > out.z { (out.x, out.z) = (Float(f.phase), much) }
            if activity == .downloading || activity == .syncing, much > out.w { (out.y, out.w) = (Float(f.phase), much) }
        }
        return out
    }
}
