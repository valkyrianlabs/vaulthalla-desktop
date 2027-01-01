import Foundation
import simd

/// The realm between two frames: places and colours ease towards what the scene says, nodes assemble and let go, the
/// camera follows, and each flow's particles advance by the time that passed. No GPU here, so its rules are tested in
/// milliseconds.
struct FlowSimulation: Sendable {
    struct NodeState: Sendable {
        var node: FlowNode
        var place: SIMD2<Double>
        var velocity = SIMD2<Double>.zero
        var target: SIMD2<Double>
        /// Seconds since it began to assemble; below zero it waits for what it hangs on.
        var age = 0.0
        var leaving = false
        /// 0 to 1 while it leaves: its light lets go.
        var release = 0.0
        var color: SIMD3<Float>
        var light = 0.0
        var activity = 0.0
        /// 0 to 1 once after coming back online: a light runs round the ring.
        var sweep = 1.0
        /// Under the pointer, selected, lit (1) or receding, in view (0 while the camera is with another server): eased.
        var lift = 0.0, chosen = 0.0, emphasis = 1.0, shown = 1.0
        /// Out of view while the camera is with a server it doesn't belong to.
        var isAway = false

        /// 0 to 1: the ring draws itself, then the glyph settles.
        var assembly: Double { min(max(age / FlowSimulation.assembling, 0), 1) }
        var world: SIMD3<Double> { FlowSimulation.world(place, node.kind) + SIMD3(0, 0.10 * lift, 0) }
        var radius: Double { FlowSimulation.radius(node.kind) * (1 + 0.14 * lift) }
    }

    struct LinkState: Sendable {
        var link: FlowLink
        var age = 0.0
        var leaving = false
        var release = 0.0
        var activity = 0.0
        /// What it was before its state last changed, and 0 to 1 since: a cut strand reconnects, a strand comes apart.
        var former = FlowLink.State.connected
        var change = 1.0
        var emphasis = 1.0
        /// Between two others while the camera is with one server: out of view, as the nodes that don't belong to it.
        var shown = 1.0, isAway = false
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

    /// Seconds: a strand grows (`growing`), and from there the ring draws and the glyph settles (`assembling` in all).
    static let growing = 0.34, assembling = 0.80
    /// A node that leaves is gone after this; what stays has closed up by then too.
    static let releasing = 0.46
    /// A cut strand grows together and its light runs out to both ends.
    static let mending = 0.90
    /// What waits for the node it hangs on starts this much after it.
    static let stagger = 0.16
    /// Springs, per second: 98% there after 5.8 over this. Places close in half a second, the camera flies in 0.9.
    static let placing = 11.0, flying = 6.5, zooming = 18.0

    /// What the host gave, all of it; `scene` is what is drawn of it at this width.
    private(set) var given = FlowScene()
    private(set) var scene = FlowScene()
    private(set) var layout = RealmLayout()
    private(set) var nodes: [String: NodeState] = [:]
    private(set) var links: [String: LinkState] = [:]
    private(set) var flows: [FlowKey: FlowState] = [:]
    private(set) var camera = FlowCamera()
    private(set) var time = 0.0
    private(set) var detail = FlowDetail.full
    private(set) var hovered: FlowNode.ID?
    private(set) var selected: FlowNode.ID?
    /// The server (or this Mac) the camera is with; `nil` for the whole realm.
    private(set) var focus: FlowNode.ID?
    private(set) var zoom = 1.0
    /// The upper left part of the view the host writes in, 0 to 1 of its width and height: no node or name goes there.
    private(set) var corner = SIMD2<Double>.zero
    /// What the host laid over the view (a card), 0 to 1 of its width and height: names keep out from under it.
    private(set) var cover: Cover?
    private var pan = SIMD2<Double>.zero
    /// What just happened and is shown once.
    var events = FlowEventQueue()
    /// Where the pointer is over the view, 0 to 1 from the top left; `nil` outside.
    private(set) var pointer: SIMD2<Double>?
    /// The pointer eased: how far it is there, and where the eye leans with it, -1 to 1 from the middle.
    private(set) var presence = 0.0, gaze = SIMD2<Double>.zero
    /// How lit what stands back still is.
    var dimmest = 0.15
    /// Goes up whenever words may need new places: they are placed for where things come to rest, once.
    private(set) var revision = 0

    /// How far each strand bows, by its two ends: where it hangs now, and where it is going.
    private var bows: [[String]: (now: Double, target: Double)] = [:]
    private var fitted = (distance: 14.0, target: SIMD3<Double>.zero)
    /// The same without what the host laid over the view.
    private var uncovered = (distance: 14.0, target: SIMD3<Double>.zero)
    private var fittedFor: Fit?
    private var cameraVelocity = SIMD4<Double>.zero
    private var cameraPace = FlowSimulation.flying
    private var aspect = 1.6
    private var nodeThroughput: [String: Double] = [:]

    /// The nodes in drawing order (their first appearance), so equal scenes give equal frames.
    private(set) var nodeOrder: [String] = []
    private(set) var linkOrder: [String] = []

    // MARK: Input

    mutating func show(_ new: FlowScene) {
        guard new != given else { return }
        given = new
        if let focus, !new.nodes.contains(where: { $0.id == focus }) { self.focus = nil }
        if let selected, !new.nodes.contains(where: { $0.id == selected }) { self.selected = nil }
        if let hovered, !new.nodes.contains(where: { $0.id == hovered }) { self.hovered = nil }
        arrange()
    }

    /// A realm shown before, looked at again: everything stands where it stood and is at rest, so that only what has changed
    /// since plays when the present scene is shown.
    mutating func resume(_ before: FlowScene, layout: RealmLayout) {
        self.layout = layout
        show(before)
        settle()
    }

    /// Where things stood when the app last ran: whoever comes finds its place again.
    mutating func recall(_ layout: RealmLayout) { self.layout = layout }

    /// How wide the view is, in points: what is too much for it folds away.
    mutating func setWidth(_ points: Double) {
        let next = FlowDetail(width: points, now: isMeasured ? detail : nil)
        isMeasured = true
        guard next != detail else { return }
        detail = next
        arrange()
    }

    private mutating func arrange() {
        scene = detail == .folded ? given.foldingQuietVaults(open: focus, keep: Set([selected, focus].compactMap { $0 }).union(eventful)) : given
        revision += 1
        // Everybody keeps a place, folded or not, so the realm is the same one when the view is widened again.
        layout.update(given)
        let focused = focus.map { FocusLayout.places(scene, on: $0, from: layout.positions) }
        let ids = Set(scene.nodes.map(\.id)), givenIDs = Set(given.nodes.map(\.id))
        var through: [String: Double] = [:]
        for link in scene.links {
            through[link.from, default: 0] += link.bytesPerSecond
            through[link.to, default: 0] += link.bytesPerSecond
        }
        nodeThroughput = through

        let waits = arrivals(ids)
        for node in scene.nodes {
            let home = layout.positions[node.id] ?? .zero, place = focused?[node.id] ?? home
            let away = focused != nil && focused![node.id] == nil
            if var state = nodes[node.id] {
                if state.node.state == .offline, node.state != .offline, node.state != .unknown { state.sweep = 0 }
                if state.leaving { (state.leaving, state.release) = (false, 0) }
                (state.node, state.target, state.isAway) = (node, place, away)
                nodes[node.id] = state
            } else {
                // A vault that was folded into its server comes out of it.
                let start = wasFolded.contains(node.id) ? node.home.flatMap { nodes[$0]?.place } ?? place : place
                nodes[node.id] = NodeState(node: node, place: start, target: place, age: -(waits[node.id] ?? 0),
                                           color: FlowPalette.color(node.state), shown: away ? 0 : 1, isAway: away)
                nodeOrder.append(node.id)
            }
        }
        wasFolded = givenIDs.subtracting(ids)
        for id in nodes.keys where !ids.contains(id) {
            nodes[id]!.leaving = true
            // Folded, not gone: it goes into its server.
            if givenIDs.contains(id), let home = nodes[id]!.node.home, let target = nodes[home]?.target { nodes[id]!.target = target }
        }

        let drawn = scene.links.filter { ids.contains($0.from) && ids.contains($0.to) && $0.from != $0.to }
        let linkIDs = Set(drawn.map(\.id))
        for link in drawn {
            if var state = links[link.id] {
                if state.link.state != link.state { (state.former, state.change) = (state.link.state, 0) }
                if state.leaving { (state.leaving, state.release) = (false, 0) }
                state.link = link
                links[link.id] = state
            } else {
                links[link.id] = LinkState(link: link, age: min(nodes[link.from]!.age, nodes[link.to]!.age, 0))
                linkOrder.append(link.id)
            }
        }
        for id in links.keys where !linkIDs.contains(id) { links[id]!.leaving = true }
        let core = focus.map { scene.core(of: $0) }
        for link in drawn { links[link.id]!.isAway = core.map { !$0.contains(link.from) && !$0.contains(link.to) } ?? false }

        hangStrands(drawn)
        aimFlows(drawn)
        refit()
    }

    /// Where something is being shown: no vault folds away under it.
    private var eventful: Set<FlowNode.ID> {
        events.places.reduce(into: []) { out, place in
            switch place {
            case .node(let id): out.insert(id)
            case .link(let id): if let link = given.links.first(where: { $0.id == id }) { out.formUnion([link.from, link.to]) }
            }
        }
    }

    // MARK: What happens

    /// Shows these once each, when there is room (``FlowEventQueue``).
    mutating func play(_ new: [FlowEvent]) {
        guard !new.isEmpty else { return }
        events.add(new)
        if detail == .folded { arrange() }
    }

    /// What happened stands long enough in a picture that holds still.
    mutating func dismissEvents() { events.clear() }

    private func isThere(_ place: FlowEvent.Place) -> Bool {
        switch place {
        case .node(let id): nodes[id].map { !$0.isAway } ?? false
        case .link(let id): links[id].map { !$0.isAway && nodes[$0.link.from]?.isAway == false && nodes[$0.link.to]?.isAway == false } ?? false
        }
    }

    // MARK: The pointer

    /// The pointer is over the view, or `nil`: it left. The realm leans a little towards it and its light lies on the floor.
    mutating func point(at place: SIMD2<Double>?) { pointer = place.map { simd_clamp($0, .zero, .one) } }

    private var gazeGoal: SIMD2<Double> { pointer.map { $0 * 2 - 1 } ?? .zero }
    /// How far the camera turns with the pointer, in radians.
    static let leaning = SIMD2(0.040, 0.026)

    /// Vaults the host gave that this width folds away.
    private var wasFolded: Set<String> = []
    private var isMeasured = false

    /// How long each newcomer waits: a server for this Mac, a vault for its server, a bucket for its vault.
    private func arrivals(_ ids: Set<String>) -> [String: Double] {
        var waits: [String: Double] = [:]
        let new = scene.nodes.filter { nodes[$0.id] == nil }
        let mac = scene.nodes.first { $0.kind == .thisMac }?.id
        for kind in [FlowNode.Kind.thisMac, .server, .vault, .bucket] {
            for node in new where node.kind == kind {
                let parent: String? = switch kind {
                case .thisMac: nil
                case .server: mac
                case .vault: node.home
                case .bucket: scene.links.lazy.compactMap { $0.from == node.id ? $0.to : $0.to == node.id ? $0.from : nil }.first
                }
                waits[node.id] = parent.flatMap { waits[$0] }.map { $0 + Self.stagger + 0.08 * Self.hash(node.id) } ?? 0
            }
        }
        return waits
    }

    private mutating func hangStrands(_ drawn: [FlowLink]) {
        let spans = Set((drawn.filter { links[$0.id]?.isAway == false }.map { [$0.from, $0.to] } + scene.nodes.compactMap { n in n.home.map { [$0, n.id] } })
            .filter { nodes[$0[0]]?.isAway != true && nodes[$0[1]]?.isAway != true })
        // A strand that is fading out keeps its shape until it is gone.
        let leaving = Set(links.values.filter { $0.leaving || $0.isAway || nodes[$0.link.from]?.isAway == true || nodes[$0.link.to]?.isAway == true }
            .map { [$0.link.from, $0.link.to] })
        bows = bows.filter { spans.contains($0.key) || leaving.contains($0.key) }
        let places = nodes.mapValues(\.target)
        guard places != hungFor || !spans.isSubset(of: bows.keys) else { return }
        hungFor = places
        for span in spans {
            let bow = clearBow(span[0], span[1], keeping: bows[span]?.target)
            bows[span] = (bows[span]?.now ?? bow, bow)
        }
    }

    private var hungFor: [String: SIMD2<Double>] = [:]

    private mutating func aimFlows(_ drawn: [FlowLink]) {
        for key in flows.keys { flows[key]!.target = 0 }
        for link in drawn where link.state == .connected {
            guard let a = nodes[link.from], let b = nodes[link.to], !a.isAway, !b.isAway, links[link.id]?.isAway == false else { continue }
            for (activity, rates) in Dictionary(grouping: link.flows, by: \.activity) {
                let rate = rates.reduce(0) { $0 + FlowRate.clean($1.bytesPerSecond) }
                guard rate > 0 else { continue }
                let travel = FlowRate.travelTime(rate) * min(max(simd_distance(a.target, b.target) / 1.5, 0.4), 2.2), speed = 1 / travel
                let key = FlowKey(link: link.id, activity: activity)
                var state = flows[key] ?? FlowState(phase: Self.hash(link.id + activity.words), speed: speed, targetSpeed: speed)
                // A bead is larger than a comet and stands for more; a mirror's two strands share the count.
                state.target = max(FlowRate.particlesUnderWay(rate, travelTime: travel) * (activity == .syncing ? 0.45 : activity == .mirroring ? 0.6 : 1), 1)
                state.targetSpeed = speed
                state.targetIntensity = FlowRate.intensity(rate)
                flows[key] = state
            }
        }
    }

    // MARK: Pointing, selecting, moving the camera

    mutating func hover(_ id: FlowNode.ID?) {
        guard id != hovered else { return }
        hovered = id
        revision += 1
    }

    mutating func select(_ id: FlowNode.ID?) {
        guard id != selected, id == nil || nodes[id!].map({ !$0.leaving && !$0.isAway }) == true else { return }
        selected = id
        revision += 1
        if cover != nil { refit() }
    }

    static func canFocus(_ kind: FlowNode.Kind) -> Bool { kind == .server || kind == .thisMac }

    /// Flies to a server and opens its vaults and buckets around it, or back to the whole realm.
    mutating func focus(on id: FlowNode.ID?) {
        guard id != focus, id == nil || given.nodes.contains(where: { $0.id == id && Self.canFocus($0.kind) }) else { return }
        focus = id
        hovered = nil
        (zoom, pan, cameraPace) = (1, .zero, Self.flying)
        arrange()
        if let selected, nodes[selected]?.isAway != false { self.selected = nil }
    }

    static let zoomLimits = 1.0...3.2

    /// Zooms about a point of the view (0 to 1 from the top left), which stays where it is. False at the limits.
    @discardableResult
    mutating func zoom(by factor: Double, at point: SIMD2<Double>) -> Bool {
        let next = min(max(zoom * factor, Self.zoomLimits.lowerBound), Self.zoomLimits.upperBound)
        guard factor.isFinite, abs(next - zoom) > 1e-6 else { return false }
        let goal = goalCamera, held = goal.ground(at: SIMD2(point.x * 2 - 1, 1 - point.y * 2))
        let target = held + (goal.target - held) * (zoom / next)
        zoom = next
        movePan(to: SIMD2(target.x - fitted.target.x, target.z - fitted.target.z))
        return true
    }

    /// Drags the realm by a part of the view's height. Zoomed out there is nowhere to go.
    @discardableResult
    mutating func pan(by delta: SIMD2<Double>) -> Bool {
        guard zoom > 1 else { return false }
        let height = 2 * goalCamera.distance * tan(FlowCamera.fieldOfView / 2)
        movePan(to: pan - SIMD2(delta.x * height, delta.y * height / sin(FlowCamera.pitch)))
        return true
    }

    /// Back to where everything is in view.
    mutating func resetZoom() {
        guard zoom != 1 else { return }
        (zoom, pan, cameraPace) = (1, .zero, Self.flying)
        revision += 1
    }

    /// The realm can't be pushed out of the view: the camera stays over what is drawn, and home at zoom 1.
    private mutating func movePan(to wanted: SIMD2<Double>) {
        let places = nodes.values.filter { !$0.leaving && !$0.isAway }.map(\.target)
        guard let first = places.first else { pan = .zero; return }
        let low = places.reduce(first) { simd_min($0, $1) }, high = places.reduce(first) { simd_max($0, $1) }
        let slack = 1 - 1 / zoom, home = SIMD2(fitted.target.x, fitted.target.z)
        pan = simd_clamp(wanted, (low - home) * slack, (high - home) * slack)
        // Nor over a corner where nothing stands: some node stays well in view.
        let center = home + pan, reach = 0.7 * fitted.distance / zoom * tan(FlowCamera.fieldOfView / 2)
        if let near = places.min(by: { simd_distance($0, center) < simd_distance($1, center) }), simd_distance(near, center) > reach {
            pan += (near - center) * (1 - reach / simd_distance(near, center))
        }
        cameraPace = Self.zooming
        revision += 1
    }

    /// Where the camera comes to rest.
    private var goalCamera: FlowCamera {
        var goal = FlowCamera()
        goal.aspect = aspect
        goal.distance = fitted.distance / zoom
        goal.target = fitted.target + SIMD3(pan.x, 0, pan.y)
        return goal
    }

    mutating func setAspect(_ value: Double) {
        guard value > 0, abs(value - aspect) > 0.001 else { return }
        aspect = value
        refit()
        restCamera()
        revision += 1
    }

    mutating func setCorner(_ value: SIMD2<Double>) {
        let next = simd_clamp(value, .zero, SIMD2(0.7, 0.7))
        guard simd_distance(next, corner) > 0.002 else { return }
        corner = next
        refit()
        revision += 1
    }

    struct Cover: Sendable, Equatable {
        var middle: SIMD2<Double>, half: SIMD2<Double>
        init(_ rect: CGRect, in size: CGSize) {
            (middle, half) = ([rect.midX / size.width, rect.midY / size.height], [rect.width / size.width / 2, rect.height / size.height / 2])
        }
    }

    mutating func setCover(_ next: Cover?) {
        guard next != cover else { return }
        cover = next
        refit()
        revision += 1
    }

    /// How much something laid there would hide, once everything is at rest: a node counts whole when its middle is under
    /// it, less where only its rings or its name are.
    func hidden(by cover: Cover) -> Double {
        let rest = atRest(uncovered: true), size = SIMD2(aspect, 1)
        return rest.nodes.values.reduce(0) { sum, node in
            guard !node.leaving, !node.isAway else { return sum }
            let p = rest.camera.project(node.world), at = SIMD2((p.x + 1) / 2, (1 - p.y) / 2)
            let apart = simd_length(simd_max((abs(at - cover.middle) - cover.half) * size, .zero))
            // A name reaches about this far, in parts of the view's height.
            let reach = 0.07, weight = node.node.kind == .server || node.node.kind == .thisMac ? 2.0 : 1
            return sum + weight * max(1 - apart / reach, 0)
        }
    }

    private mutating func restCamera() {
        let goal = goalCamera
        (camera.aspect, camera.distance, camera.target, cameraVelocity) = (aspect, goal.distance, goal.target, .zero)
    }

    /// Everything the camera's place follows from: with the same, it stays.
    private struct Fit: Equatable {
        var places: [String: SIMD2<Double>], aspect: Double, corner: SIMD2<Double>, cover: Cover?, selected: FlowNode.ID?, focus: FlowNode.ID?
    }

    private mutating func refit() {
        let shown = nodes.values.filter { !$0.leaving && !$0.isAway }.sorted { $0.node.id < $1.node.id }
        let next = Fit(places: Dictionary(shown.map { ($0.node.id, $0.target) }, uniquingKeysWith: { a, _ in a }), aspect: aspect, corner: corner,
                       cover: cover, selected: cover == nil ? nil : selected, focus: focus)
        defer { if time == 0 { restCamera() } }
        guard next != fittedFor else { return }
        fittedFor = next
        var probe = FlowCamera()
        // A plain scene is not blown up to fill the window, and a node that comes or goes barely moves the camera.
        probe.fit(shown.map { Self.world($0.target, $0.node.kind) }, aspect: aspect, closest: focus == nil ? 6.5 : 5.2, fill: focus == nil ? 1 : 0.88)
        probe.clear(corner: corner, of: shown.map { (Self.world($0.target, $0.node.kind), Self.radius($0.node.kind)) }, fill: focus == nil ? 1 : 0.94)
        uncovered = (probe.distance, probe.target)
        if let cover, let selected {
            // What the card is about stays in sight beside it.
            let telling = scene.related(to: selected)
            probe.clear(cover: (cover.middle, cover.half), corner: corner, of: shown.map {
                (Self.world($0.target, $0.node.kind), Self.radius($0.node.kind), telling.contains($0.node.id))
            })
        }
        fitted = (probe.distance, probe.target)
        cameraPace = Self.flying
    }

    // MARK: Time

    /// Something travels, or a change is still easing.
    var isMoving: Bool {
        if !flows.isEmpty || (!events.isEmpty && !events.isResting) { return true }
        if abs(presence - (pointer == nil ? 0 : 1)) > 0.01 || simd_distance(gaze, gazeGoal) > 0.004 { return true }
        let goal = goalCamera
        if abs(goal.distance - camera.distance) > 0.01 || simd_distance(goal.target, camera.target) > 0.004 { return true }
        let marks = emphasis()
        return links.values.contains { $0.leaving || $0.age < Self.growing || $0.change < 1 || abs($0.shown - ($0.isAway ? 0 : 1)) > 0.01 } || nodes.values.contains { s in
            s.leaving || s.age < Self.assembling || s.sweep < 1 || simd_distance(s.place, s.target) > 0.002
                || abs(s.lift - (s.node.id == hovered ? 1 : 0)) > 0.01 || abs(s.chosen - (s.node.id == selected ? 1 : 0)) > 0.01
                || abs(s.shown - (s.isAway ? 0 : 1)) > 0.01 || abs(s.emphasis - marks.of(s.node.id)) > 0.01
        }
    }

    /// Who is lit while something is selected.
    private struct Emphasis {
        var core: Set<String>?, related: Set<String> = [], beside: Set<String> = [], dimmest = 0.15
        func of(_ id: String) -> Double { core == nil ? (beside.contains(id) ? 0.55 : 1) : related.contains(id) ? 1 : dimmest }
        func of(_ link: FlowLink) -> Double { core.map { $0.contains(link.from) || $0.contains(link.to) } ?? true ? 1 : dimmest * 0.8 }
    }

    private func emphasis() -> Emphasis {
        guard let selected else {
            // With one server, this Mac and the others it is linked to stand back a little.
            guard let focus else { return Emphasis() }
            let core = scene.core(of: focus)
            return Emphasis(beside: Set(scene.nodes.filter { ($0.kind == .server || $0.kind == .thisMac) && !core.contains($0.id) }.map(\.id)))
        }
        return Emphasis(core: scene.core(of: selected), related: scene.related(to: selected), dimmest: dimmest)
    }

    mutating func step(_ elapsed: Double) {
        // A pause is not caught up on: at most a few frames' worth passes at once.
        let dt = min(max(elapsed, 0), 0.1)
        time += dt
        ease(1 - exp(-dt / 0.28), quick: 1 - exp(-dt / 0.09), dt: dt)
        for key in flows.keys {
            flows[key]!.phase = (flows[key]!.phase + flows[key]!.speed * dt).truncatingRemainder(dividingBy: 1)
        }
        // The light finds the pointer at once, the eye follows it.
        presence += ((pointer == nil ? 0 : 1) - presence) * (1 - exp(-dt / 0.16))
        gaze += (gazeGoal - gaze) * (1 - exp(-dt / 0.38))
        // The drift is a few points on screen, however near the camera is.
        let drift = fitted.distance > 0 ? min(camera.distance / fitted.distance, 1) : 1
        camera.yaw = drift * (0.034 * sin(time * 2 * .pi / 70) + Self.leaning.x * gaze.x)
        camera.pitchOffset = drift * (0.012 * sin(time * 2 * .pi / 53) - Self.leaning.y * gaze.y)
        let changed = events.step(dt)
        if changed || !events.playing.isEmpty { events.settle(where: isThere) }
        if changed, detail == .folded { arrange() }
    }

    /// Everything where the scene says, at once: the still frame. Time doesn't pass, so playing on from it is seamless. What
    /// just happened stands beside its place, without travelling.
    mutating func settle() {
        events.rest()
        events.settle(where: isThere)
        (pointer, presence) = (nil, 0)
        for id in nodes.keys {
            (nodes[id]!.sweep, nodes[id]!.age, nodes[id]!.place, nodes[id]!.velocity) = (1, Self.assembling, nodes[id]!.target, .zero)
            if nodes[id]!.leaving { nodes[id]!.release = 1 }
        }
        for id in links.keys {
            (links[id]!.age, links[id]!.change) = (Self.growing, 1)
            if links[id]!.leaving { links[id]!.release = 1 }
        }
        restCamera()
        ease(1, quick: 1, dt: 0)
    }

    /// The realm as it comes to rest, seen without the camera's drift: what words are placed for.
    /// `uncovered`: with nothing of the host's laid over it.
    func atRest(uncovered isUncovered: Bool = false) -> FlowSimulation {
        var rest = self
        if isUncovered { rest.fitted = uncovered }
        rest.settle()
        (rest.camera.yaw, rest.camera.pitchOffset) = (0, 0)
        return rest
    }

    /// A critically damped spring, solved exactly, so any frame rate gives the same motion: it sets off gently from
    /// rest, and a new goal bends it instead of jerking it.
    static func spring<V: SIMD>(_ x: inout V, _ v: inout V, to goal: V, pace w: Double, dt: Double) where V.Scalar == Double {
        let fade = exp(-w * dt), d = x - goal, c = v + d * w
        x = goal + (d + c * dt) * fade
        v = (v - c * (w * dt)) * fade
    }

    private mutating func ease(_ k: Double, quick: Double, dt: Double) {
        let lit = emphasis()
        for id in nodeOrder {
            var s = nodes[id]!
            s.age = min(s.age + dt, Self.assembling)
            if s.leaving { s.release = min(s.release + dt / Self.releasing, 1) }
            Self.spring(&s.place, &s.velocity, to: s.target, pace: Self.placing, dt: dt)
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
            s.lift += ((id == hovered ? 1 : 0) - s.lift) * quick
            s.chosen += ((id == selected ? 1 : 0) - s.chosen) * quick
            s.emphasis += (lit.of(id) - s.emphasis) * (1 - pow(1 - quick, 0.6))
            s.shown += ((s.isAway ? 0 : 1) - s.shown) * quick
            nodes[id] = s.leaving && s.release >= 1 ? nil : s
        }
        nodeOrder.removeAll { nodes[$0] == nil }
        for id in linkOrder {
            var s = links[id]!
            s.age = min(s.age + dt, Self.growing)
            if s.leaving || nodes[s.link.from]?.leaving == true || nodes[s.link.to]?.leaving == true { s.release = min(s.release + dt / Self.releasing, 1) }
            s.change = min(s.change + dt / Self.mending, 1)
            s.activity += (FlowRate.intensity(s.link.bytesPerSecond) - s.activity) * k
            s.emphasis += (lit.of(s.link) - s.emphasis) * (1 - pow(1 - quick, 0.6))
            s.shown += ((s.isAway ? 0 : 1) - s.shown) * quick
            links[id] = (s.leaving && s.release >= 1) || nodes[s.link.from] == nil || nodes[s.link.to] == nil ? nil : s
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
        for span in bows.keys { bows[span]!.now += (bows[span]!.target - bows[span]!.now) * (1 - pow(1 - k, 1.7)) }
        let goal = goalCamera
        var at = SIMD4(camera.target, camera.distance)
        Self.spring(&at, &cameraVelocity, to: SIMD4(goal.target, goal.distance), pace: cameraPace, dt: dt)
        (camera.target, camera.distance, camera.aspect) = (SIMD3(at.x, at.y, at.z), at.w, aspect)
    }

    // MARK: Places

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

    /// How far the strand between two nodes bows now.
    func bow(_ from: String, _ to: String) -> Double { bows[[from, to]]?.now ?? 0 }

    /// 1 while a strand swings to a new side or a node travels, 0 near rest: words wait for them to arrive.
    func swing(_ link: FlowLink) -> Double {
        let bow = bows[[link.from, link.to]] ?? (0, 0)
        return max(Self.smooth((abs(bow.now - bow.target) - 0.012) / 0.06), max(travel(link.from), travel(link.to)))
    }
    func travel(_ id: String) -> Double { nodes[id].map { Self.smooth((simd_distance($0.place, $0.target) - 0.05) / 0.25) } ?? 0 }

    /// What can be pointed at, in view heights from the top left.
    var targets: FlowTargets {
        FlowTargets(all: scene.readingOrder.compactMap { id in
            guard let s = nodes[id], !s.leaving, !s.isAway else { return nil }
            let c = camera.project(s.world)
            return .init(id: id, center: SIMD2((c.x + 1) / 2 * aspect, (1 - c.y) / 2), radius: s.radius / tan(FlowCamera.fieldOfView / 2) / c.z / 2)
        })
    }

    /// Where a node is once everything has arrived, 0 to 1 from the top left.
    func restingPlace(_ id: String) -> SIMD2<Double>? {
        let rest = atRest(uncovered: true)
        return rest.nodes[id].map { rest.camera.project($0.world) }.map { SIMD2(($0.x + 1) / 2, (1 - $0.y) / 2) }
    }

    /// The node under a point (0 to 1, from the top left).
    func node(at point: SIMD2<Double>) -> String? { targets.hit(SIMD2(point.x * aspect, point.y)) }

    static func smooth(_ x: Double) -> Double { let x = min(max(x, 0), 1); return x * x * (3 - 2 * x) }

    /// 0 to 1, the same for the same text on every run (`Hasher` isn't).
    static func hash(_ text: String) -> Double {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { h = (h ^ UInt64(byte)) &* 0x100_0000_01b3 }
        h ^= h >> 32
        return Double((h &* 0x9E37_79B9_7F4A_7C15) >> 11) / Double(1 << 53)
    }
}

/// How much a view of some width shows: second lines go first, then quiet vaults fold into their servers.
enum FlowDetail: Sendable, Hashable {
    case full, names, folded

    /// A width that wavers round a limit changes nothing until it is 20 points past it.
    init(width: Double, now: FlowDetail? = nil) {
        let slack: (FlowDetail) -> Double = { now == $0 ? 20 : 0 }
        self = width >= 1_000 - slack(.full) + (now == .names ? 20 : 0) ? .full
            : width >= 760 - slack(.names) + (now == .folded ? 20 : 0) ? .names : .folded
    }
}
