import Foundation
import Metal
import simd

/// The realm's names and figures: what each says, where it stands (``LabelLayout``) and how it comes and goes. Places are
/// chosen when the scene, the size, the pointer or the zoom changes, for where things come to rest, never per frame:
/// words that changed sides while the camera drifts would be motion that means nothing. Words that do move fade out and
/// in again; they never slide across a node.
@MainActor
final class FlowWords {
    private struct Line { var key: FlowLabels.Key, color: SIMD3<Float> }
    private struct Block {
        var id: String
        var lines: [Line]
        var rank: Int
        var isNeeded = false
        /// What it belongs to: a node, or a link.
        var isNode: Bool
    }
    private struct Shown { var place: LabelLayout.Place, alpha: Double }

    private let labels = FlowLabels()
    private var wanted: [String: LabelLayout.Place] = [:]
    private var shown: [String: Shown] = [:]
    private var stamp: (revision: Int, width: Int, height: Int, scale: Double)?
    var texture: (any MTLTexture)? { labels.texture }
    /// Increase Contrast: no name is faint.
    var increasesContrast = false { didSet { if oldValue != increasesContrast { stamp = nil } } }

    /// On which side each name stands while nothing is selected, pointed at or zoomed, by how much the width shows: what the
    /// app keeps for its next run. Names arrive there as their servers answer, whatever the order.
    struct Usual: Sendable, Codable, Equatable {
        private var full: [FlowNode.ID: LabelLayout.Spot] = [:], names: [FlowNode.ID: LabelLayout.Spot] = [:], folded: [FlowNode.ID: LabelLayout.Spot] = [:]
        subscript(detail: FlowDetail) -> [FlowNode.ID: LabelLayout.Spot] {
            get { switch detail { case .full: full; case .names: names; case .folded: folded } }
            set { switch detail { case .full: full = newValue; case .names: names = newValue; case .folded: folded = newValue } }
        }
    }
    private(set) var usual = Usual()
    /// The realm may still be filling up: since when nobody came or went, by its own time.
    private var steadySince = 0.0, present: Set<FlowNode.ID> = []
    private var mayKeep = false

    func recall(_ kept: Usual) { usual = kept }

    /// Keeps the names' sides once the realm stands: when all it knew are back, or nobody came for a minute.
    /// True when there is something new to keep.
    func keepSides(_ simulation: FlowSimulation) -> Bool {
        guard mayKeep else { return false }
        let missing = !Set(usual[simulation.detail].keys).isSubset(of: wanted.keys)
        guard isSettled ? !missing : simulation.time - steadySince > (missing ? 60 : 5) else { return false }
        mayKeep = false
        let before = usual
        for (id, place) in wanted where simulation.nodes[id] != nil { usual[simulation.detail][id] = place.spot }
        // Those who left long ago make room.
        if missing { usual[simulation.detail] = usual[simulation.detail].filter { wanted[$0.key] != nil || usual[simulation.detail].count < 400 } }
        return usual != before
    }

    var isMoving: Bool { wanted.count != shown.count || shown.contains { $0.value.alpha < 0.99 || wanted[$0.key] != $0.value.place } }

    func step(_ dt: Double) {
        for (id, var s) in shown {
            let stays = wanted[id] == s.place
            s.alpha = min(max(s.alpha + (stays ? dt / 0.22 : -dt / 0.12), 0), 1)
            if !stays, s.alpha <= 0 {
                guard let next = wanted[id] else { shown[id] = nil; continue }
                s.place = next
            }
            shown[id] = s
        }
        for (id, place) in wanted where shown[id] == nil { shown[id] = Shown(place: place, alpha: 0) }
    }

    func settle() { shown = wanted.mapValues { Shown(place: $0, alpha: 1) } }

    // MARK: What is said

    /// How far a node's rings reach, in its radii.
    static func reach(_ kind: FlowNode.Kind, chosen: Bool) -> Double {
        switch kind {
        case .thisMac: chosen ? 1.70 : 1.46
        case .server: chosen ? 1.54 : 1.28
        case .vault, .bucket: chosen ? 1.56 : 1.12
        }
    }

    private func blocks(_ simulation: FlowSimulation) -> [Block] {
        var out: [Block] = []
        let asked = Set([simulation.hovered, simulation.selected].compactMap { $0 })
        let core = asked.reduce(into: Set<String>()) { $0.formUnion(simulation.scene.core(of: $1)) }
        let busy = Set(simulation.scene.links.filter { $0.bytesPerSecond > 0 }.flatMap { [$0.from, $0.to] })
        for id in simulation.nodeOrder {
            guard let s = simulation.nodes[id], !s.isAway else { continue }
            let node = s.node, big = node.kind == .thisMac || node.kind == .server, isAsked = asked.contains(id)
            let dim = node.state == .offline || node.state == .unknown, alarm = node.state == .warning || node.state == .error
            let faint = increasesContrast ? FlowPalette.textMuted : FlowPalette.textFaint
            let name = increasesContrast ? (dim ? FlowPalette.textMuted : FlowPalette.text) : dim ? FlowPalette.textFaint : big ? FlowPalette.text : mix(FlowPalette.text, FlowPalette.textMuted, t: 0.35)
            var lines = [Line(key: .init(text: node.name, style: big ? .title : .name), color: name)]
            // A narrow view keeps the second line for what needs attention, and for servers that vaults folded into.
            let second = simulation.detail == .full || alarm || isAsked || (simulation.detail == .folded && big)
            if let detail = node.detail, !detail.isEmpty, second {
                lines.append(Line(key: .init(text: detail, style: .detail), color: alarm ? FlowPalette.color(node.state) : faint))
            }
            let rank = isAsked ? 0 : node.kind == .thisMac ? 0 : big ? 1 : alarm ? 2 : busy.contains(id) ? 4 : 5
            out.append(Block(id: id, lines: lines, rank: rank, isNeeded: true, isNode: true))
        }
        for id in simulation.linkOrder {
            guard let link = simulation.links[id]?.link, simulation.links[id]?.isAway == false, simulation.nodes[link.from]?.isAway == false, simulation.nodes[link.to]?.isAway == false else { continue }
            let isAsked = core.contains(link.from) || core.contains(link.to)
            if let note = link.note, !note.isEmpty, link.state != .connected {
                out.append(Block(id: id, lines: [Line(key: .init(text: note, style: .note), color: FlowSimulation.color(link.state))], rank: 2, isNode: false))
            } else if link.bytesPerSecond >= (isAsked || simulation.focus != nil ? FlowRate.floor : 1_000_000) {
                // Figures only where much moves; pointing at a node shows the rest of its own.
                out.append(Block(id: id, lines: [Line(key: .init(text: FlowRate.text(link.bytesPerSecond), style: .note), color: FlowPalette.cyanLight)],
                                 rank: isAsked ? 1 : 3, isNode: false))
            }
        }
        return out
    }

    // MARK: Where

    /// Words in points: each line's box without the empty room round it in the atlas.
    private func size(_ lines: ArraySlice<Line>, scale: Double) -> SIMD2<Double> {
        var out = SIMD2<Double>.zero
        for (i, line) in lines.enumerated() {
            guard let entry = labels.entries[line.key] else { continue }
            let size = SIMD2<Double>(entry.size) / scale - 2 * Double(FlowLabels.margin)
            out = SIMD2(max(out.x, size.x), i == 0 ? size.y : Self.leading(lines) + size.y)
        }
        return out
    }

    private static func leading(_ lines: ArraySlice<Line>) -> Double { lines.first?.key.style == .title ? 18 : 15.5 }

    private struct View {
        var camera: FlowCamera, size: SIMD2<Double>
        var lens: Double { size.y / 2 / tan(FlowCamera.fieldOfView / 2) }
        func point(_ p: SIMD3<Double>) -> (at: SIMD2<Double>, perUnit: Double) {
            let c = camera.project(p)
            return (SIMD2((c.x + 1) / 2, (1 - c.y) / 2) * size, lens / c.z)
        }
    }

    /// Half the width of a strand with what travels on it, in points.
    private static func half(_ link: FlowLink, _ perUnit: Double) -> Double {
        guard link.bytesPerSecond > 0 else { return link.state == .connected || link.state == .down ? 1 : 3 }
        let i = FlowRate.intensity(link.bytesPerSecond), moving = Set(link.flows.filter { FlowRate.clean($0.bytesPerSecond) > 0 }.map(\.activity))
        if moving.contains(.mirroring) { return 0.046 * perUnit + 4 }
        if moving == [.syncing] { return 5 }
        return (0.016 + 0.040 * i) * perUnit * (moving.count > 1 ? 1.9 : 1) + 3
    }

    static func strand(_ curve: FlowSimulation.Curve, _ t: Double) -> SIMD3<Double> { curve.at(curve.trim.0 + (curve.trim.1 - curve.trim.0) * t) }

    private func place(_ blocks: [Block], _ simulation: FlowSimulation, size: SIMD2<Double>, scale: Double) {
        let rest = simulation.atRest(), scene = rest.instances(), view = View(camera: rest.camera, size: size)
        var layout = LabelLayout(size: size, corner: simulation.corner * size), discs: [String: LabelLayout.Disc] = [:]
        if let cover = simulation.cover { layout.cover = .init(center: cover.middle * size, half: cover.half * size) }
        for (i, node) in scene.nodes.enumerated() {
            let (at, perUnit) = view.point(SIMD3(Double(node.place.x), Double(node.place.y), Double(node.place.z))), r = Double(node.place.w) * perUnit
            guard i < scene.ids.count, let s = rest.nodes[scene.ids[i]] else { layout.discs.append(.init(center: at, radius: r * 1.12)); continue }
            let disc = LabelLayout.Disc(center: at, radius: r * Self.reach(s.node.kind, chosen: rest.selected == s.node.id))
            layout.discs.append(disc)
            discs[s.node.id] = disc
            if s.node.state == .warning || s.node.state == .error {
                let small = s.node.kind == .vault || s.node.kind == .bucket
                layout.discs.append(.init(center: at + SIMD2(1, -1) * r * (small ? 0.92 : 0.80), radius: r * (small ? 0.62 : 0.36)))
            }
        }
        func path(_ id: String, _ curve: FlowSimulation.Curve, _ link: FlowLink?) -> LabelLayout.Path {
            let points = (0...32).map { view.point(Self.strand(curve, Double($0) / 32)) }
            return .init(id: id, points: points.map(\.at), half: link.map { Self.half($0, points[16].perUnit) } ?? 1,
                         isBright: link.map { $0.bytesPerSecond > 0 || $0.state == .stalled || $0.state == .failing } ?? false)
        }
        layout.paths = scene.notes.map { path($0.link.id, $0.curve, $0.link) } + scene.ties.enumerated().map { path("tie \($0.offset)", $0.element, nil) }
        let items = blocks.compactMap { block -> LabelLayout.Item? in
            let whole = self.size(block.lines[...], scale: scale), short = block.lines.count > 1 ? self.size(block.lines[..<1], scale: scale) : nil
            if block.isNode {
                // Off the edge of a zoomed view there is nothing to name.
                guard let disc = discs[block.id], disc.center.x > 0, disc.center.y > 0, disc.center.x < size.x, disc.center.y < size.y else { return nil }
                // Nor under what the host laid over it.
                if let cover = layout.cover, cover.distance(disc.center) == 0 { return nil }
                return .init(id: block.id, subject: .node(disc), size: whole, short: short, rank: block.rank, isNeeded: block.isNeeded,
                             usual: usual[simulation.detail][block.id])
            }
            return .init(id: block.id, subject: .strand(block.id), size: whole, short: nil, rank: block.rank)
        }
        wanted = layout.places(for: items, keeping: wanted)
        let ids = Set(simulation.nodes.keys)
        if ids != present { (present, steadySince) = (ids, simulation.time) }
        mayKeep = simulation.selected == nil && simulation.hovered == nil && simulation.focus == nil && simulation.zoom == 1 && simulation.cover == nil
    }

    /// The names' places for a view of this size, without drawing them (tests).
    func arrange(_ simulation: FlowSimulation, width: Double, height: Double) -> [String: LabelLayout.Place] {
        let blocks = blocks(simulation)
        labels.prepare(Set(blocks.flatMap { $0.lines.map(\.key) }), scale: 1, gpu: nil, commands: nil)
        place(blocks, simulation, size: SIMD2(width, height), scale: 1)
        return wanted
    }

    // MARK: Drawing

    func glyphs(_ simulation: FlowSimulation, _ scene: FlowSimulation.Instances, width: Int, height: Int, scale: Double, gpu: FlowGPU,
                commands: any MTLCommandBuffer) -> [FlowRenderer.Glyph] {
        let blocks = blocks(simulation), size = SIMD2(Double(width), Double(height)) / scale
        labels.prepare(Set(blocks.flatMap { $0.lines.map(\.key) }), scale: CGFloat(scale), gpu: gpu, commands: commands)
        if stamp.map({ $0 != (simulation.revision, width, height, scale) }) ?? true {
            let isFirst = stamp == nil
            stamp = (simulation.revision, width, height, scale)
            place(blocks, simulation, size: size, scale: scale)
            if isFirst || isSettled { settle() }
        }
        let view = View(camera: simulation.camera, size: size), margin = Double(FlowLabels.margin)
        let notes = Dictionary(scene.notes.map { ($0.link.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [FlowRenderer.Glyph] = []
        for block in blocks {
            guard let s = shown[block.id], s.alpha > 0.003 else { continue }
            let lines = s.place.isShort ? block.lines[..<1] : block.lines[...], whole = self.size(lines, scale: scale)
            let anchor: SIMD3<Double>, middle: SIMD2<Double>, present: Double
            var side = 0.0  // -1: the lines end at the node, 1: they start there
            switch s.place.spot {
            case .beside(let place), .further(let place, _):
                let away = if case .further(_, let away) = s.place.spot { away } else { 0.0 }
                guard let node = simulation.nodes[block.id] else { continue }
                anchor = node.world
                let kind = node.node.kind, plain = Self.reach(kind, chosen: false), ring = Self.reach(kind, chosen: true)
                let radius = node.radius * (plain + (ring - plain) * node.chosen) * view.point(anchor).perUnit
                middle = LabelLayout.offset(place, radius: radius + away, size: whole)
                side = place == .below || place == .above ? 0 : middle.x > 0 ? 1 : -1
                present = FlowSimulation.smooth((node.assembly - 0.55) / 0.40) * (1 - FlowSimulation.smooth(node.release * 2.2)) * node.shown * (0.32 + 0.68 * node.emphasis)
                    * (1 - simulation.travel(block.id))
            case .along(let t, let above, let away):
                guard let note = notes[block.id] else { continue }
                anchor = Self.strand(note.curve, t)
                let (at, perUnit) = view.point(anchor), ahead = view.point(Self.strand(note.curve, t + 0.03)).at
                middle = LabelLayout.offset(above: above, away: away, along: ahead - at, half: Self.half(note.link, perUnit), size: whole)
                present = note.presence * (1 - simulation.swing(note.link))
            }
            // At the edge of a zoomed view words fade as they leave, rather than being cut.
            let reach = abs(view.point(anchor).at + middle - size / 2) + whole / 2, inside = simd_reduce_min(size / 2 - reach)
            let alpha = present * s.alpha * FlowSimulation.smooth(inside / 5)
            guard alpha > 0.003 else { continue }
            for (i, line) in lines.enumerated() {
                guard let entry = labels.entries[line.key] else { continue }
                let box = SIMD2<Double>(entry.size) / scale, inner = box.x - 2 * margin
                let left = middle.x + side * (inner - whole.x) / 2 - box.x / 2
                let top = middle.y - whole.y / 2 - margin + (i == 0 ? 0 : Self.leading(lines))
                out.append(.init(place: SIMD4(SIMD3<Float>(anchor), 0), box: SIMD4(Float(left * scale), Float(top * scale), entry.size.x, entry.size.y),
                                 uv: entry.uv, color: SIMD4(line.color, Float(increasesContrast ? min(alpha * 1.5, 1) : alpha))))
            }
        }
        return out
    }

    /// Holding still: words take their places at once.
    var isSettled = false
}
