import AppKit
import Metal
import Testing
import simd
@testable import VHFlow

/// Words that lie on something: the defect of the first version.
@Suite struct LabelLayoutTests {
    typealias Item = LabelLayout.Item

    /// Everything the placement promises, checked on its own geometry.
    static func problems(_ layout: LabelLayout, _ items: [Item], _ places: [String: LabelLayout.Place]) -> [String] {
        var out: [String] = [], boxes: [(String, LabelLayout.Box)] = []
        for item in items {
            guard let place = places[item.id], let box = layout.box(item, place) else { continue }
            for disc in layout.discs where box.depth(disc) > 0 { out.append("\(item.id) on a node") }
            for path in layout.paths where path.isBright {
                if path.points.contains(where: { box.distance($0) < path.half }) { out.append("\(item.id) on \(path.id)") }
            }
            for (id, other) in boxes where box.overlap(other) > 0 { out.append("\(item.id) on \(id)") }
            if box.center.x - box.half.x < 0 || box.center.y - box.half.y < 0 || box.center.x + box.half.x > layout.size.x
                || box.center.y + box.half.y > layout.size.y { out.append("\(item.id) cut off") }
            boxes.append((item.id, box))
        }
        return out
    }

    static func line(_ id: String, _ a: SIMD2<Double>, _ b: SIMD2<Double>, half: Double = 8, isBright: Bool = true) -> LabelLayout.Path {
        .init(id: id, points: (0...32).map { mix(a, b, t: Double($0) / 32) }, half: half, isBright: isBright)
    }

    /// Worth: catches the collisions of the busy realm's upper left corner: two buckets, a wide bright strand between them.
    @Test func aCrowdedCornerFindsAPlaceForEverything() {
        var layout = LabelLayout()
        let discs = ["a": LabelLayout.Disc(center: [120, 190], radius: 22), "b": .init(center: [255, 215], radius: 22), "c": .init(center: [315, 335], radius: 20)]
        layout.discs = Array(discs.values)
        layout.paths = [Self.line("ac", [135, 205], [300, 325]), Self.line("bc", [275, 220], [400, 260], half: 5)]
        let items = discs.keys.sorted().map { Item(id: $0, subject: .node(discs[$0]!), size: [76, 28], short: [76, 15], rank: 4) }
            + [Item(id: "ac", subject: .strand("ac"), size: [46, 13], rank: 3), Item(id: "bc", subject: .strand("bc"), size: [58, 13], rank: 3)]
        let places = layout.places(for: items)
        #expect(places.count == 5)
        #expect(Self.problems(layout, items, places) == [])
        #expect(places == layout.places(for: items.reversed()))
    }

    @Test func aNameHangsUnderItsNodeWhenNothingIsThere() {
        var layout = LabelLayout()
        layout.discs = [.init(center: [500, 400], radius: 20)]
        let item = Item(id: "a", subject: .node(layout.discs[0]), size: [60, 28], rank: 1)
        #expect(layout.places(for: [item])["a"] == .init(spot: .beside(.below)))
        // Words that have a good place keep it: a preference alone moves nothing.
        let now = LabelLayout.Place(spot: .beside(.right))
        #expect(layout.places(for: [item], keeping: ["a": now])["a"] == now)
    }

    /// Worth: catches words that vanish while they could be shorter, and ones that lie on something rather than give way.
    @Test func withoutRoomTheSecondLineGoesFirstThenTheName() throws {
        var layout = LabelLayout()
        let node = LabelLayout.Disc(center: [500, 400], radius: 20)
        // Bright strands all round, room for one line below.
        layout.discs = [node]
        layout.paths = [Self.line("top", [380, 370], [620, 370]), Self.line("left", [470, 370], [470, 500]), Self.line("right", [530, 370], [530, 500]),
                        Self.line("bottom", [380, 460], [620, 460])]
        func place(_ short: SIMD2<Double>?, needed: Bool = false) -> LabelLayout.Place? {
            layout.places(for: [.init(id: "a", subject: .node(node), size: [30, 40], short: short, rank: 5, isNeeded: needed)])["a"]
        }
        #expect(place([30, 14]) == .init(spot: .beside(.below), isShort: true))
        // With no shorter form it looks beyond the strands, and lies on nothing there either.
        let further = try #require(place(nil))
        #expect(Self.problems(layout, [.init(id: "a", subject: .node(node), size: [30, 40], rank: 5)], ["a": further]) == [])
        // Shut in all round, it goes; what is needed stays.
        for y in stride(from: 250.0, through: 550, by: 12) { layout.paths.append(Self.line("wall \(y)", [350, y], [650, y])) }
        #expect(place(nil) == nil)
        #expect(place(nil, needed: true) != nil)
    }

    /// Worth: catches a name under the card that says more about its node.
    @Test func aNameKeepsOutFromUnderTheCard() throws {
        var layout = LabelLayout()
        layout.discs = [.init(center: [500, 400], radius: 20)]
        layout.cover = .init(center: [600, 520], half: [146, 90])
        let item = Item(id: "a", subject: .node(layout.discs[0]), size: [60, 28], rank: 5, isNeeded: true)
        let place = try #require(layout.places(for: [item])["a"]), box = try #require(layout.box(item, place))
        #expect(box.overlap(try #require(layout.cover)) == 0)
    }

    /// Worth: catches the figure of a level, a steep or an upright strand lying on it.
    @Test(arguments: [SIMD2<Double>(200, 0), [200, 80], [120, 200], [0, 200], [-150, 90]])
    func aFigureStandsBesideItsStrand(way: SIMD2<Double>) {
        var layout = LabelLayout()
        layout.paths = [Self.line("s", [600, 400], [600, 400] + way, half: 12)]
        let item = Item(id: "s", subject: .strand("s"), size: [60, 13], rank: 3), places = layout.places(for: [item])
        #expect(places["s"]?.spot == .along(0.5, above: true, away: 0))
        #expect(Self.problems(layout, [item], places) == [])
    }
}

@Suite struct FlowTargetsTests {
    static let cross = FlowTargets(all: [
        .init(id: "middle", center: [5, 5], radius: 1), .init(id: "left", center: [2, 5.5], radius: 1), .init(id: "right", center: [8, 5], radius: 1),
        .init(id: "far right", center: [12, 5], radius: 1), .init(id: "up", center: [5.5, 1], radius: 1), .init(id: "down", center: [4, 9], radius: 1),
    ])

    @Test func aClickFindsTheNearestNodeOrNothing() {
        #expect(Self.cross.hit([5.2, 5]) == "middle")
        #expect(Self.cross.hit([6.4, 5]) == "middle")   // a little outside the ring
        #expect(Self.cross.hit([6.6, 5]) == "right")
        #expect(Self.cross.hit([10, 8]) == nil)
    }

    @Test func arrowsGoToTheNextNodeThatWay() {
        #expect(FlowTargets.Direction.allCases.map { Self.cross.next($0, from: "middle") } == ["left", "right", "up", "down"])
        #expect(Self.cross.next(.right, from: "right") == "far right")
        #expect(Self.cross.next(.right, from: "far right") == nil)
        #expect(Self.cross.next(.left, from: "gone") == "middle")
    }

    /// Worth: catches a view that swallows Tab for ever.
    @Test func tabWalksAllAndLeavesAtEitherEnd() {
        #expect(Self.cross.step(1, from: nil) == "middle" && Self.cross.step(-1, from: nil) == "down")
        #expect(Self.cross.step(1, from: "middle") == "left")
        #expect(Self.cross.step(1, from: "down") == nil && Self.cross.step(-1, from: "middle") == nil)
        let order = FlowScene.previewBusy.readingOrder
        #expect(order.prefix(4) == ["mac", "own-documents", "own-ledger", "northstar"])
        #expect(Set(order).count == FlowScene.previewBusy.nodes.count && order.count == FlowScene.previewBusy.nodes.count)
    }
}

@Suite struct FocusLayoutTests {
    /// Worth: catches vaults on top of each other in the open fan, from one vault to twenty, whichever side the server is on.
    @Test(arguments: [1, 2, 5, 7, 8, 12, 20], [0, 2])
    func nothingOverlaps(vaults: Int, server: Int) {
        var scene = RealmLayoutTests.scene(servers: 3, vaults: vaults)
        for i in 0..<min(vaults, 5) {
            scene.nodes.append(FlowNode(id: "b\(i)", name: "B", kind: .bucket))
            scene.links.append(FlowLink(from: "s\(server)/\(i)", to: "b\(i)"))
        }
        let places = FocusLayout.places(scene, on: "s\(server)", from: RealmLayoutTests.laidOut(scene).positions)
        #expect(places.count == 2 + vaults + min(vaults, 5))  // the server, this Mac, its vaults and their buckets
        let kinds = Dictionary(uniqueKeysWithValues: scene.nodes.map { ($0.id, $0.kind) }), all = places.sorted { $0.key < $1.key }
        for (i, a) in all.enumerated() {
            for b in all[(i + 1)...] {
                let touching = FlowSimulation.radius(kinds[a.key]!) + FlowSimulation.radius(kinds[b.key]!)
                #expect(simd_distance(a.value, b.value) > touching * 1.1, "\(a.key) and \(b.key)")
            }
        }
    }

    @Test func onlyWhatBelongsIsInIt() {
        let scene = FlowScene.previewBusy, base = RealmLayoutTests.laidOut(scene).positions
        #expect(Set(FocusLayout.places(scene, on: "northstar", from: base).keys)
            == ["northstar", "ns-archive", "ns-photos", "ns-family", "ns-more", "b2-archive", "aws-photos", "mac", "atlas"])
        #expect(FocusLayout.places(scene, on: "gone", from: base).isEmpty)
    }
}

@Suite struct FlowInteractionTests {
    static func shown(_ scene: FlowScene = .previewBusy) -> FlowSimulation { FlowSimulationTests.shown(scene) }

    /// Worth: catches a flight that doesn't come back to the same realm, and nodes out of view that still take clicks.
    @Test func theCameraFliesToAServerAndBack() {
        var s = Self.shown()
        let before = s.nodes.mapValues(\.place), camera = s.camera
        s.focus(on: "studio")
        #expect(s.isMoving)
        for _ in 0..<150 { s.step(1 / 60) }
        #expect(s.camera.distance < camera.distance * 0.9)
        #expect(Set(s.targets.all.map(\.id)) == ["studio", "st-design", "st-notes", "r2-design", "mac"])
        #expect(s.targets.all.allSatisfy { $0.center.x > 0 && $0.center.x < 1.6 && $0.center.y > 0 && $0.center.y < 1 })
        s.select("atlas")
        #expect(s.selected == nil)  // not there to be selected
        s.focus(on: nil)
        s.settle()
        #expect(s.nodes.mapValues(\.place) == before)
        #expect(abs(s.camera.distance - camera.distance) < 1e-9)
        s.focus(on: "ns-archive")
        #expect(s.focus == nil)  // a vault opens in the host
    }

    @Test func aServerThatLeavesTakesTheFocusAndTheSelectionWithIt() {
        var s = Self.shown()
        s.focus(on: "studio")
        s.select("st-design")
        #expect(s.selected == "st-design")
        var scene = FlowScene.previewBusy
        scene.nodes.removeAll { $0.id == "studio" || $0.home == "studio" }
        s.show(scene)
        #expect(s.focus == nil && s.selected == nil)
    }

    /// Worth: catches a selection that dims what belongs to it, or doesn't dim the rest.
    @Test func selectingLightsWhatBelongsTogether() {
        var s = Self.shown()
        s.select("ns-archive")
        s.settle()
        #expect(s.nodes.filter { $0.value.emphasis == 1 }.keys.sorted() == ["b2-archive", "northstar", "ns-archive"])
        #expect(s.nodes["ns-archive"]!.chosen == 1)
        #expect(s.links["ns-archive→b2-archive"]!.emphasis == 1 && s.links["mac→northstar"]!.emphasis < 0.3)
        s.select(nil)
        s.settle()
        #expect(s.nodes.values.allSatisfy { $0.emphasis == 1 && $0.chosen == 0 })
    }

    /// Worth: catches a pinch that slides away from the fingers, and a realm lost outside the view.
    @Test func zoomHoldsWhatIsUnderThePointerWithinLimits() {
        var s = Self.shown()
        let at = SIMD2(0.42, 0.45)
        func ground() -> SIMD3<Double> { s.atRest().camera.ground(at: [at.x * 2 - 1, 1 - at.y * 2]) }
        let held = ground()
        let isCloser = s.zoom(by: 1.5, at: at)
        #expect(isCloser)
        #expect(simd_distance(ground(), held) < 1e-6)
        s.zoom(by: 100, at: at)
        #expect(s.zoom == FlowSimulation.zoomLimits.upperBound)
        let past = s.zoom(by: 2, at: at), nonsense = s.zoom(by: .nan, at: at)
        #expect(!past && !nonsense)
        for _ in 0..<50 { s.pan(by: [3, -2]) }
        s.settle()
        #expect(s.targets.all.contains { $0.center.x > 0 && $0.center.x < 1.6 && $0.center.y > 0 && $0.center.y < 1 })
        s.zoom(by: 0.01, at: at)
        #expect(s.zoom == 1)
        #expect(simd_distance(s.atRest().camera.target, Self.shown().camera.target) < 1e-9)
        let moved = s.pan(by: [1, 1])
        #expect(!moved)
    }

    /// Worth: catches a fold that rearranges the realm: widening the window must bring back the one that was there.
    @Test func foldingAndUnfoldingKeepsThePlaces() {
        var s = Self.shown()
        let before = s.nodes.mapValues(\.place)
        s.setWidth(600)
        s.settle()
        #expect(s.nodes["ns-more"] == nil && s.nodes["ns-archive"]?.place == before["ns-archive"])
        s.focus(on: "northstar")
        s.settle()
        #expect(s.nodes["ns-more"] != nil)  // the open server shows all it has
        s.focus(on: nil)
        s.setWidth(1440)
        s.settle()
        #expect(s.nodes.mapValues(\.place) == before)
    }
}

@Suite struct ArrivalTests {
    /// Worth: catches a node that is there before the strand that brings it, and one that never finishes.
    @Test func newcomersWaitForWhatTheyHangOn() {
        var s = FlowSimulation()
        s.show(.previewCalm)
        let age = { (id: String) in s.nodes[id]!.age }
        #expect(age("mac") == 0 && age("mac") > age("northstar") && age("northstar") > age("ns-archive") && age("ns-archive") > age("b2-archive"))
        for _ in 0..<120 { s.step(1 / 60) }
        #expect(s.nodes.values.allSatisfy { $0.assembly == 1 } && s.links.values.allSatisfy { $0.age == FlowSimulation.growing })
        // A strand grows from what was there: here from its far end.
        var scene = FlowScene.previewCalm
        scene.nodes.append(FlowNode(id: "new", name: "New", kind: .server))
        scene.links.append(FlowLink(id: "new", from: "new", to: "mac"))
        s.show(scene)
        for _ in 0..<8 { s.step(1 / 60) }
        let grown = s.instances().links.map(\.params.y).filter { abs($0) < 0.999 }
        #expect(grown.count == 1 && grown[0] < -0.05)
    }

    /// Worth: catches a layout that is still closing long after a departure, or snaps shut.
    @Test func theLayoutClosesInHalfASecond() {
        var s = FlowSimulationTests.shown(.previewCalm)
        var scene = FlowScene.previewCalm
        scene.nodes.removeAll { $0.id == "ns-photos" }
        scene.links.removeAll { $0.from == "ns-photos" }
        let was = s.nodes["ns-archive"]!.place
        s.show(scene)
        let way = simd_distance(was, s.nodes["ns-archive"]!.target)
        #expect(way > 0.05)
        func left() -> Double { simd_distance(s.nodes["ns-archive"]!.place, s.nodes["ns-archive"]!.target) / way }
        for _ in 0..<19 { s.step(1 / 60) }   // 317 ms
        #expect(left() > 0.05 && s.nodes["ns-photos"] != nil)
        for _ in 0..<18 { s.step(1 / 60) }   // 617 ms
        #expect(left() < 0.02 && s.nodes["ns-photos"] == nil)
    }

    /// Worth: catches a recovered link that just changes colour: the mark lets go, the gap closes, once.
    @Test func aRecoveredLinkReconnectsOnce() {
        var s = FlowSimulationTests.shown(.previewTrouble)
        let marks = { (s: FlowSimulation) in s.instances().nodes.count - s.instances().ids.count }
        #expect(marks(s) == 2)
        s.show(.previewCalm)
        #expect(s.links["ns-archive→b2-archive"]!.former == .stalled && s.links["ns-archive→b2-archive"]!.change == 0)
        #expect(marks(s) == 2)
        for _ in 0..<60 { s.step(1 / 60) }
        #expect(marks(s) == 0 && s.links["ns-archive→b2-archive"]!.change == 1)
        var scene = FlowScene.previewCalm
        scene.nodes[1].detail = "1.11 TB"
        s.show(scene)
        #expect(s.links["ns-archive→b2-archive"]!.change == 1)
    }
}

@Suite struct FlowRangeTests {
    /// Worth: catches an SDR display that looks different because another one can go brighter.
    @Test func withoutHeadroomNothingChanges() {
        #expect(FlowRange.top(1) == 1 && FlowRange.top(0) == 1 && FlowRange.top(.nan) == 1)
        #expect(FlowRange.glow(1) == 1)
        #expect(FlowRange.top(16) == FlowRange.brightest)
        #expect(!FlowRange.isWanted(potential: 1, lowPowerMode: false, isHot: false))
        #expect(!FlowRange.isWanted(potential: 2, lowPowerMode: true, isHot: false))
        #expect(FlowRange.isWanted(potential: 2, lowPowerMode: false, isHot: false))
    }

    @Test(arguments: [1, 1.4, 3])
    func theCurveRisesAndStaysBelowItsTop(top: Double) {
        let values = stride(from: 0.0, through: 12, by: 0.05).map { FlowRange.shown($0, top: top) }
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 } && values.last! <= top)
        #expect(FlowRange.shown(0.4, top: top) == 0.4)
        #expect(abs((FlowRange.shown(0.551, top: top) - 0.55) / 0.001 - 1) < 0.01)  // no kink at the knee
    }
}

@Suite struct FlowShadersTests {
    /// Worth: catches a build that ships a stale or broken library and then draws nothing: it must fall back.
    @Test func aLibraryThatIsMissingOrBrokenIsNotUsed() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: "vhflow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(FlowShaders.built(for: device, in: [folder]) == nil)
        let shaders = folder.appending(path: "VaulthallaKit_VHFlow.bundle/Shaders")
        try FileManager.default.createDirectory(at: shaders, withIntermediateDirectories: true)
        try Data("not a library".utf8).write(to: shaders.appending(path: FlowShaders.builtName))
        #expect(FlowShaders.built(for: device, in: [folder]) == nil)
    }
}

@MainActor @Suite struct FlowCanvasTests {
    /// Worth: catches a realm VoiceOver can't enter, also before the GPU is ready. No window: only the view's own answers.
    @Test func everyNodeIsAnElementWithItsSummary() throws {
        let canvas = FlowCanvas()
        defer { canvas.stop() }
        canvas.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        canvas.show(.previewTrouble)
        let elements = try #require(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(elements.map { $0.accessibilityIdentifier() } == FlowScene.previewTrouble.readingOrder)
        #expect(elements.allSatisfy { $0.accessibilityRole() == .button })
        #expect(elements.first { $0.accessibilityIdentifier() == "atlas" }?.accessibilityLabel()?.hasPrefix("Atlas, server, offline") == true)
    }
}

@Suite struct UnshownFramesTests {
    /// Worth: catches the main thread held for a whole refresh, and a picture that stands still for good after a lost handler.
    @Test func twoOnTheirWayLeaveNoRoomUntilOneIsShown() {
        let frames = UnshownFrames()
        frames.sent(now: 1)
        #expect(frames.hasRoom(now: 1.01))
        frames.sent(now: 1.01)
        #expect(!frames.hasRoom(now: 1.02))
        frames.shown()
        #expect(frames.hasRoom(now: 1.03))
        frames.sent(now: 1.03)
        #expect(!frames.hasRoom(now: 1.2))
        #expect(frames.hasRoom(now: 1.3))
    }
}
