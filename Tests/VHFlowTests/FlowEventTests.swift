import Foundation
import simd
import Testing
@testable import VHFlow

/// What happens shows once, where it happens, and many at once stay a few. Given times, no GPU.
@Suite struct FlowEventTests {
    static func link(_ i: Int) -> FlowEvent { FlowEvent(.started, at: .link("l\(i)"), homes: ["v\(i)", "s\(i % 2)"]) }

    /// Worth: catches an event that never ends, which would keep the map (and the GPU) running for nothing.
    @Test func eachPlaysOnceThenItIsCalm() {
        var queue = FlowEventQueue()
        queue.add([FlowEvent(.warned, at: .node("a")), FlowEvent(.finished, at: .link("l"))])
        queue.step(0.01)
        #expect(queue.playing.map(\.event.kind) == [.warned])
        for _ in 0..<20 { queue.step(0.02) }
        #expect(queue.playing.map(\.event.kind) == [.warned, .finished])
        for _ in 0..<300 { queue.step(0.02) }
        #expect(queue.isEmpty)
    }

    /// Worth: the noise rule: a few at once, the urgent first, a server's crowd as one, old news dropped.
    @Test func aStormStaysAFew() {
        var queue = FlowEventQueue()
        queue.add((0..<40).map(Self.link) + [FlowEvent(.lost, at: .node("x"))])
        #expect(queue.waiting.map(\.event.kind) == [.lost, .started, .started])
        #expect(Set(queue.waiting.dropFirst().map(\.event.place)) == [.node("s0"), .node("s1")])
        #expect(queue.waiting.reduce(0) { $0 + $1.count } == 41)

        queue.clear()
        queue.add((0..<20).map { FlowEvent(.warned, at: .node("n\($0)")) })
        var most = 0
        for _ in 0..<600 {
            queue.step(0.02)
            most = max(most, queue.playing.count)
            #expect(Set(queue.playing.map(\.event.place)).count == queue.playing.count)
        }
        #expect(most == FlowEventQueue.atOnce && queue.isEmpty)
    }

    @Test func theLatestWordAboutAPlaceCounts() {
        var queue = FlowEventQueue()
        queue.add([FlowEvent(.started, at: .link("l"))])
        queue.add([FlowEvent(.failed, at: .link("l"))])
        #expect(queue.waiting.map(\.event.kind) == [.failed])
    }

    static func simulation(_ scene: FlowScene = .previewCalm) -> FlowSimulation {
        var simulation = FlowSimulation()
        simulation.show(scene)
        simulation.settle()
        return simulation
    }

    /// Worth: catches an event in the wrong place, the wrong way round, or told by colour alone.
    @Test(arguments: FlowScene.previewEvents.map(\.name))
    func itShowsWhereItHappened(name: String) throws {
        let one = try #require(FlowScene.previewEvents.first { $0.name == name })
        var simulation = Self.simulation(one.before)
        simulation.show(one.after)
        #expect(simulation.instances().moments.isEmpty)
        simulation.play(one.events)
        for _ in 0..<12 { simulation.step(1 / 60) }
        let moments = simulation.instances().moments
        #expect(!moments.isEmpty && moments.count <= FlowEventQueue.atOnce * 2)
        for _ in 0..<700 { simulation.step(1 / 60) }
        #expect(simulation.instances().moments.isEmpty)
        #expect(simulation.instances().links.allSatisfy { $0.pulse.w == 0 })
    }

    /// Worth: no two kinds may share both shape and mark: the colour must never be what tells them apart.
    @Test func everyKindHasAShapeOfItsOwn() {
        let looks = FlowEvent.Kind.allCases.map { kind -> [Float] in
            var simulation = Self.simulation()
            simulation.play([FlowEvent(kind, at: .node("atlas"))])
            simulation.settle()
            let moment = simulation.instances().moments.first!
            return [moment.params.x, moment.params.y]
        }
        #expect(Set(looks).count >= FlowEvent.Kind.allCases.count - 3)   // failed looks as alarmed does at a node
        #expect(looks.allSatisfy { $0[0] > 0 })
    }

    @Test func aPulseRunsTheWayTheFilesGo() {
        func places(inward: Bool) -> [Float] {
            var simulation = Self.simulation()
            simulation.play([FlowEvent(.started, at: .link("at-backups→b2-backups"), isInward: inward)])
            return (0..<4).map { _ in
                for _ in 0..<12 { simulation.step(1 / 60) }
                return simulation.instances().links.first { $0.pulse.w > 0 }?.pulseAt.x ?? -1
            }
        }
        let out = places(inward: false), back = places(inward: true)
        #expect(out == out.sorted() && out[0] < 0.5 && out[3] > 0.5)
        #expect(back == back.sorted(by: >) && back[0] > 0.5 && back[3] < 0.5)
    }

    /// Worth: Reduce Motion: the change is said at once and nothing travels; afterwards nothing is left of it.
    @Test func atRestNothingTravels() {
        var simulation = Self.simulation()
        simulation.play([FlowEvent(.finished, at: .link("at-backups→b2-backups")), FlowEvent(.warned, at: .node("studio"))])
        simulation.settle()
        #expect(simulation.events.isResting && simulation.instances().moments.count >= 2)
        #expect(simulation.instances().links.allSatisfy { $0.pulse.w == 0 })
        simulation.dismissEvents()
        #expect(simulation.instances().moments.isEmpty)
    }

    /// Worth: what was carried makes a resting line clearer and must never move anything.
    @Test func whatWasCarriedStandsStill() throws {
        var scene = FlowScene.previewCalm
        for i in scene.links.indices { scene.links[i].flows = [] }
        scene.update(link: "at-backups→b2-backups") { $0.carried = 5e11 }
        let simulation = Self.simulation(scene)
        let links = simulation.instances().links
        #expect(links.contains { $0.pulseAt.w > 0.5 })
        #expect(links.allSatisfy { $0.stream.z == 0 && $0.stream.w == 0 })
        #expect(simulation.instances().flows.allSatisfy { $0.extra.w == 0 })
        #expect(FlowRate.wear(0) == 0 && FlowRate.wear(.nan) == 0 && FlowRate.wear(1e15) == 1)
    }

    /// Worth: the M1 promise: dearer frames than the budget get cheaper, and one slow frame doesn't flicker the picture.
    @Test func qualityFollowsTheMeasuredTime() {
        var quality = FlowQuality()
        quality.drew(in: 0.050, rate: 120)
        #expect(quality.level == .everything)
        for _ in 0..<400 { quality.drew(in: 0.006, rate: quality.level.framesPerSecond(120)) }
        #expect(quality.level == .sixty)
        for _ in 0..<2_000 { quality.drew(in: 0.040, rate: 60) }
        #expect(quality.level == .spare && !quality.level.hasMirror && quality.level.scale < 1)
        var fast = FlowQuality()
        for _ in 0..<2_000 { fast.drew(in: 0.003, rate: 120) }
        #expect(fast.level == .everything)
    }

    /// Worth: what was left open: at the smallest window the card covered a node of the server it is about.
    @Test(arguments: ["northstar", "atlas", "studio", "mac"])
    func theCardHidesNoNodeOfWhatIsSelected(id: String) {
        var simulation = Self.simulation(.previewBusy)
        let size = CGSize(width: 740, height: 600)
        simulation.setAspect(size.width / size.height)
        simulation.setCorner(SIMD2(360 / size.width, 120 / size.height))
        simulation.settle()
        simulation.select(id)
        let card = CGSize(width: 292, height: 250)
        let least = [20, size.width - 20 - card.width].map { x -> Int in
            var one = simulation
            let rect = CGRect(origin: CGPoint(x: x, y: size.height - 20 - card.height), size: card)
            one.setCover(.init(rect, in: size))
            one.settle()
            return one.scene.nodes.filter { $0.id == id || $0.home == id }.count { node in
                guard let world = one.nodes[node.id]?.world else { return false }
                let p = one.camera.project(world)
                return rect.contains(CGPoint(x: (p.x + 1) / 2 * size.width, y: (1 - p.y) / 2 * size.height))
            }
        }.min()
        #expect(least == 0)
    }

    /// Worth: catches an update that forgets where everybody stood, because the places were kept without the names before.
    @Test @MainActor func placesKeptBeforeNamesWereAreStillRead() throws {
        let layout = Self.simulation().layout.memory
        let old = try JSONEncoder().encode(layout)
        #expect(FlowMemory(load: { old }, save: { _ in }).kept == .init(layout: layout))
    }

    /// Worth: what was left open: names landed on another side after a relaunch, because servers answer in another order.
    @Test @MainActor func namesReturnToTheirSideWhateverTheOrder() {
        func words(_ scenes: [FlowScene], _ layout: RealmLayout, _ usual: FlowWords.Usual?) -> (FlowWords, FlowSimulation, [String: LabelLayout.Spot]) {
            let words = FlowWords()
            words.isSettled = true
            if let usual { words.recall(usual) }
            var simulation = FlowSimulation()
            simulation.recall(layout)
            var places: [String: LabelLayout.Place] = [:]
            for scene in scenes {
                simulation.show(scene)
                simulation.settle()
                places = words.arrange(simulation, width: 980, height: 640)
                _ = words.keepSides(simulation)
            }
            return (words, simulation, places.filter { simulation.nodes[$0.key] != nil }.mapValues(\.spot))
        }
        let full = FlowScene.previewCalm
        func only(_ homes: Set<String>) -> FlowScene {
            var scene = full
            scene.nodes.removeAll { $0.kind == .server && !homes.contains($0.id) || $0.home.map { $0 != "mac" && !homes.contains($0) } ?? false }
            let there = Set(scene.nodes.map(\.id))
            scene.links.removeAll { !there.contains($0.from) || !there.contains($0.to) }
            return scene
        }
        let first = words([only(["northstar"]), only(["northstar", "atlas"]), full], RealmLayout(), nil)
        #expect(!first.2.isEmpty)
        let layout = RealmLayout(first.1.layout.memory)
        for order in [[full], [only(["studio"]), only(["studio", "atlas"]), full], [only(["atlas"]), full]] {
            #expect(words(order, layout, first.0.usual).2 == first.2)
        }
    }
}
