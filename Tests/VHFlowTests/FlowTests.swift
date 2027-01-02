import Testing
import Foundation
import Metal
import simd
@testable import VHFlow

/// Figures to motion: the picture may be read as a gauge, so this mapping is the part that must not drift.
@Suite struct FlowRateTests {
    /// Worth: catches invented movement, the one thing the realm must never do.
    @Test(arguments: [0, -5, 0.2, .nan, .infinity, -.infinity])
    func noFigureGivesNoParticles(rate: Double) {
        #expect(FlowRate.particlesPerSecond(rate) == 0)
        #expect(FlowRate.particlesUnderWay(rate) == 0)
        #expect(FlowRate.intensity(rate) == 0)
    }

    /// Worth: catches a scale on which a faster transfer looks slower, at any size a link can have.
    @Test func moreBytesAreMoreFasterAndBrighterParticles() {
        let rates = (0...18).map { 1_000 * pow(10, Double($0) / 3) }  // 1 KB/s to 1 GB/s
        for (slow, fast) in zip(rates, rates.dropFirst()) {
            #expect(FlowRate.particlesPerSecond(slow) < FlowRate.particlesPerSecond(fast))
            #expect(FlowRate.travelTime(slow) > FlowRate.travelTime(fast))
            #expect(FlowRate.intensity(slow) < FlowRate.intensity(fast))
            #expect(FlowRate.particlesUnderWay(slow) <= FlowRate.particlesUnderWay(fast))
        }
        #expect(abs(FlowRate.particlesPerSecond(1_000_000) - 5) < 1e-9)
        #expect(abs(FlowRate.particlesPerSecond(100_000_000) - 39.7) < 0.1)
    }

    /// Worth: catches a figure that costs frames: whatever a server reports, a flow stays drawable.
    @Test func absurdRatesStayBounded() {
        #expect(FlowRate.particlesUnderWay(1e18) <= 170 * 2.4 + 1)
        #expect(FlowRate.travelTime(1e18) >= 2.3)
        #expect(FlowRate.particlesUnderWay(2) == 1)
    }

    @Test func aStallQueuesWhatIsKnownToWait() {
        #expect(FlowRate.queuedBeads(waiting: 0) == 0)
        #expect(FlowRate.queuedBeads(waiting: 1) == 1)
        #expect(FlowRate.queuedBeads(waiting: 148) == 12)
        #expect(FlowRate.queuedBeads(waiting: 5_000_000) == 14)
    }
}

@Suite struct RealmLayoutTests {
    static func laidOut(_ scene: FlowScene) -> RealmLayout {
        var layout = RealmLayout()
        layout.update(scene)
        return layout
    }

    /// Worth: catches nodes drawn on top of each other, in scenes from one server to eight with a dozen vaults each.
    @Test(arguments: [(1, 1), (1, 12), (3, 6), (5, 8), (8, 6)])
    func nothingOverlaps(servers: Int, vaults: Int) {
        let scene = Self.scene(servers: servers, vaults: vaults), layout = Self.laidOut(scene)
        #expect(layout.positions.count == scene.nodes.count)
        for (i, a) in scene.nodes.enumerated() {
            for b in scene.nodes[(i + 1)...] {
                let distance = simd_distance(layout.positions[a.id]!, layout.positions[b.id]!)
                let touching = FlowSimulation.radius(a.kind) + FlowSimulation.radius(b.kind)
                #expect(distance > touching * 1.15, "\(a.id) and \(b.id)")
            }
        }
    }

    /// Worth: catches a realm that rearranges itself when a server is paired or a vault is made: people find things by
    /// where they were.
    @Test func aNewcomerMovesNobodyFar() {
        var layout = RealmLayout()
        let before = Self.scene(servers: 3, vaults: 4)
        layout.update(before)
        let was = layout.positions
        var after = before
        after.nodes.insert(FlowNode(id: "new", name: "New", kind: .server), at: 1)
        after.nodes.append(FlowNode(id: "new/0", name: "Vault", kind: .vault, home: "new"))
        after.nodes.append(FlowNode(id: "s1/new", name: "Vault", kind: .vault, home: "s1"))
        layout.update(after)
        for (id, place) in was { #expect(simd_distance(layout.positions[id]!, place) < 0.15, "\(id)") }
        #expect(layout.positions["new"] != nil && layout.positions["s1/new"] != nil)
    }

    @Test func aServerThatLeavesMovesNobody() {
        var layout = RealmLayout()
        var scene = Self.scene(servers: 3, vaults: 4)
        layout.update(scene)
        let was = layout.positions
        scene.nodes.removeAll { $0.id.hasPrefix("s2") }
        scene.links.removeAll { $0.id.contains("s2") }
        layout.update(scene)
        #expect(layout.positions.keys.allSatisfy { !$0.hasPrefix("s2") })
        for (id, place) in layout.positions { #expect(place == was[id], "\(id)") }
    }

    /// Worth: catches a gap left open where a vault was, neighbours that run into each other closing it, and a realm that
    /// is another one when the vault comes back.
    @Test func aVaultThatLeavesLetsItsNeighboursCloseUpUntilItIsBack() {
        var layout = RealmLayout()
        let whole = Self.scene(servers: 3, vaults: 5)
        layout.update(whole)
        let was = layout.positions, gap = was["s1/2"]!
        var scene = whole
        scene.nodes.removeAll { $0.id == "s1/2" }
        layout.update(scene)
        let moved = layout.positions.filter { $0.value != was[$0.key] }
        #expect(!moved.isEmpty && moved.keys.allSatisfy { $0.hasPrefix("s1/") })
        for (id, place) in moved {
            #expect(simd_distance(place, gap) < simd_distance(was[id]!, gap), "\(id)")
            #expect(simd_distance(place, was[id]!) <= RealmLayout.largestLean + 1e-9, "\(id)")
        }
        for (i, a) in scene.nodes.enumerated() {
            for b in scene.nodes[(i + 1)...] {
                let touching = FlowSimulation.radius(a.kind) + FlowSimulation.radius(b.kind)
                #expect(simd_distance(layout.positions[a.id]!, layout.positions[b.id]!) > touching * 1.15, "\(a.id) and \(b.id)")
            }
        }
        for _ in 0..<20 { layout.update(whole); layout.update(scene) }
        layout.update(whole)
        #expect(layout.positions == was)
    }

    /// Worth: catches a map that is another one after the app is opened again. Its servers are known at once, their vaults and
    /// buckets only as each server answers, in any order.
    @Test(arguments: [["s0", "s1", "s2"], ["s2", "s0", "s1"]])
    func theNextRunFindsEverythingWhereItWas(order: [String]) throws {
        var layout = RealmLayout()
        var whole = Self.scene(servers: 3, vaults: 5)
        whole.nodes.append(FlowNode(id: "bucket", name: "Shared", kind: .bucket))
        whole.links += [FlowLink(from: "s0/1", to: "bucket"), FlowLink(from: "s1/1", to: "bucket")]
        // A history, so the places are not the ones a fresh layout gives.
        var first = whole
        first.nodes.removeAll { $0.id.hasPrefix("s1") || $0.id == "bucket" }
        layout.update(first)
        layout.update(whole)
        let was = layout.positions, kept = try JSONEncoder().encode(layout.memory)
        #expect(was != Self.laidOut(whole).positions)

        var next = RealmLayout(try JSONDecoder().decode(RealmLayout.Memory.self, from: kept))
        func scene(_ answered: Set<String>) -> FlowScene {
            var scene = whole
            scene.nodes.removeAll { node in node.home.map { $0 != "mac" && !answered.contains($0) } ?? (node.kind == .bucket && answered.count < 2) }
            let ids = Set(scene.nodes.map(\.id))
            scene.links.removeAll { !ids.contains($0.from) || !ids.contains($0.to) }
            return scene
        }
        next.update(scene([]))
        for i in 1...3 { next.update(scene(Set(order.prefix(i)))) }
        #expect(next.positions == was)
        // Nor does an empty list on the way lose them.
        next.update(FlowScene(nodes: whole.nodes.filter { $0.kind == .thisMac }))
        next.update(whole)
        #expect(next.positions == was)
    }

    /// Worth: catches a layout that depends on hashing order, or creeps a little with every poll until nothing is where it
    /// was: the same nodes stand in the same places.
    @Test func figuresAndRunsDoNotMoveAnything() {
        let calm = Self.laidOut(.previewCalm)
        #expect(calm.positions == Self.laidOut(.previewCalm).positions)
        var layout = calm
        for _ in 0..<50 { layout.update(.previewTrouble); layout.update(.previewCalm) }
        #expect(layout.positions == calm.positions)
    }

    @Test func emptyAndLoneScenesWork() {
        #expect(Self.laidOut(FlowScene()).positions.isEmpty)
        let lone = FlowScene(nodes: [FlowNode(id: "mac", name: "This Mac", kind: .thisMac)])
        #expect(Self.laidOut(lone).positions == ["mac": .zero])
        // A server without a Mac, a bucket nothing uses, a vault whose home is unknown.
        let odd = FlowScene(nodes: [
            FlowNode(id: "s", name: "S", kind: .server), FlowNode(id: "b", name: "B", kind: .bucket),
            FlowNode(id: "v", name: "V", kind: .vault, home: "gone"),
        ])
        #expect(Self.laidOut(odd).positions.values.allSatisfy { $0.x.isFinite && $0.y.isFinite })
    }

    static func scene(servers: Int, vaults: Int) -> FlowScene {
        var scene = FlowScene(nodes: [FlowNode(id: "mac", name: "This Mac", kind: .thisMac)])
        for s in 0..<servers {
            scene.nodes.append(FlowNode(id: "s\(s)", name: "Server \(s)", kind: .server))
            scene.links.append(FlowLink(from: "mac", to: "s\(s)"))
            for v in 0..<vaults { scene.nodes.append(FlowNode(id: "s\(s)/\(v)", name: "Vault \(v)", kind: .vault, home: "s\(s)")) }
        }
        return scene
    }
}

@Suite struct FlowSimulationTests {
    static func shown(_ scene: FlowScene) -> FlowSimulation {
        var simulation = FlowSimulation()
        simulation.show(scene)
        simulation.settle()
        return simulation
    }

    static let pair = [FlowNode(id: "mac", name: "This Mac", kind: .thisMac), FlowNode(id: "s", name: "S", kind: .server)]

    /// Worth: catches particles on a link that isn't moving anything: no figure, or a figure left over from before it
    /// stalled, failed or lost its server.
    @Test(arguments: FlowLink.State.allCases)
    func onlyAConnectedLinkWithAFigureCarriesParticles(state: FlowLink.State) {
        let stale = FlowScene(nodes: Self.pair, links: [
            FlowLink(from: "mac", to: "s", state: state, flows: [.init(.uploading, bytesPerSecond: 5_000_000)]),
        ])
        #expect(Self.shown(stale).flows.isEmpty == (state != .connected))
        let quiet = FlowScene(nodes: Self.pair, links: [FlowLink(from: "mac", to: "s", state: state, flows: [.init(.syncing, bytesPerSecond: 0)])])
        #expect(Self.shown(quiet).flows.isEmpty)
        #expect(!Self.shown(quiet).isMoving)
    }

    /// Worth: catches an upload that runs the wrong way, and activities that differ by colour alone.
    @Test func eachActivityHasItsOwnShapeAndDirection() throws {
        func drawn(_ activity: FlowLink.Activity) -> [FlowSimulation.FlowInstance] {
            Self.shown(FlowScene(nodes: Self.pair, links: [FlowLink(from: "mac", to: "s", flows: [.init(activity, bytesPerSecond: 5_000_000)])]))
                .instances().flows
        }
        #expect(drawn(.uploading).map(\.params.z) == [1])
        #expect(drawn(.downloading).map(\.params.z) == [-1])
        #expect(drawn(.syncing).map(\.params.z) == [1, -1])
        #expect(drawn(.mirroring).map(\.params.z) == [1])
        #expect(Set([.uploading, .syncing, .mirroring].flatMap { drawn($0).map(\.params.w) }).count == 3)
    }

    /// Worth: catches a transfer that ends with its particles still flying, or that snaps when its rate changes.
    @Test func particlesFadeAfterTheFigureGoesAndNeverJump() {
        var scene = FlowScene(nodes: Self.pair, links: [FlowLink(from: "mac", to: "s", flows: [.init(.uploading, bytesPerSecond: 80_000_000)])])
        var simulation = Self.shown(scene)
        simulation.step(1 / 60)
        let before = simulation.flows.values.first!.phase
        scene.links[0].flows = [.init(.uploading, bytesPerSecond: 100_000)]
        simulation.show(scene)
        simulation.step(1 / 60)
        #expect(abs(simulation.flows.values.first!.phase - before) < 0.02)
        scene.links[0].flows = []
        simulation.show(scene)
        for _ in 0..<240 { simulation.step(1 / 60) }
        #expect(simulation.flows.isEmpty)
        #expect(!simulation.isMoving)
    }

    /// Worth: catches particles that keep running through a link that has just stalled.
    @Test func aStallStopsWhatWasUnderWay() {
        var scene = FlowScene(nodes: Self.pair, links: [FlowLink(from: "mac", to: "s", flows: [.init(.uploading, bytesPerSecond: 80_000_000)])])
        var simulation = Self.shown(scene)
        scene.links[0].state = .stalled
        simulation.show(scene)
        for _ in 0..<15 { simulation.step(1 / 60) }
        #expect(simulation.flows.values.allSatisfy { $0.speed < 0.02 })
        for _ in 0..<30 { simulation.step(1 / 60) }
        #expect(simulation.flows.isEmpty)
    }

    /// Worth: catches a strand that snaps to another shape while it fades out.
    @Test func aRemovedLinkKeepsItsShapeWhileItFades() {
        var simulation = Self.shown(.previewBusy)
        let mirror = simulation.instances().links.count
        simulation.show(.previewTrouble)
        simulation.step(1 / 60)
        let before = simulation.links["northstar→atlas"]
        #expect(before?.leaving == true)
        #expect(simulation.bow("northstar", "atlas") != 0)
        #expect(simulation.instances().links.count == mirror)
    }

    /// Worth: catches a window that comes back after an hour and plays the hour.
    @Test func aPauseIsNotCaughtUpOn() {
        var simulation = Self.shown(.previewBusy)
        simulation.step(3_600)
        #expect(simulation.time <= 0.1)
    }

    /// Worth: catches the stalled link losing its queue or its mark, and beads shown when nothing is known to wait.
    @Test func aStalledLinkShowsItsMarkAndItsQueue() {
        func stalled(_ waiting: Int) -> FlowSimulation.Instances {
            Self.shown(FlowScene(nodes: Self.pair, links: [FlowLink(from: "mac", to: "s", state: .stalled, waiting: waiting)])).instances()
        }
        #expect(stalled(148).flows.map(\.params.w) == [FlowSimulation.ParticleStyle.held.rawValue])
        #expect(stalled(0).flows.isEmpty)
        #expect(stalled(0).nodes.count == 3)  // both nodes and the pause mark
    }

    /// Worth: catches an offline node that still glows, and one unknown that looks healthy.
    @Test func lightFollowsTheState() {
        func light(_ state: FlowNode.State) -> Double {
            Self.shown(FlowScene(nodes: [FlowNode(id: "s", name: "S", kind: .server, state: state)])).nodes["s"]!.light
        }
        #expect(light(.offline) == 0)
        #expect(light(.unknown) < light(.idle))
        #expect(light(.idle) < light(.healthy))
    }

    /// Worth: catches the ring's sweep playing on every poll instead of once, when a server is back.
    @Test func theSweepPlaysOnceWhenANodeComesBack() {
        var scene = FlowScene(nodes: [FlowNode(id: "s", name: "S", kind: .server, state: .offline)])
        var simulation = Self.shown(scene)
        scene.nodes[0].state = .healthy
        simulation.show(scene)
        #expect(simulation.nodes["s"]!.sweep == 0)
        for _ in 0..<60 { simulation.step(1 / 60) }
        #expect(simulation.nodes["s"]!.sweep == 1)
        scene.nodes[0].detail = "1 TB"
        simulation.show(scene)
        #expect(simulation.nodes["s"]!.sweep == 1)
    }

    /// Worth: catches nodes or their names cut off at the window's edge, wide or narrow, and clicks that miss.
    @Test(arguments: [0.8, 1.6, 2.6])
    func everythingIsInViewAndCanBeClicked(aspect: Double) {
        var simulation = Self.shown(.previewBusy)
        simulation.setAspect(aspect)
        for (id, state) in simulation.nodes {
            let p = simulation.camera.project(FlowSimulation.world(state.place, state.node.kind))
            #expect(abs(p.x) < 0.95 && abs(p.y) < 0.93, "\(id)")
            #expect(simulation.node(at: SIMD2((p.x + 1) / 2, (1 - p.y) / 2)) == id)
        }
        #expect(simulation.node(at: SIMD2(0.01, 0.99)) == nil)
    }

    /// Worth: catches a map that is arranged anew, and assembles itself again, each time its page is opened.
    @Test func comingBackFindsEverythingInItsPlace() {
        var scene = FlowScene(nodes: [FlowNode(id: "mac", name: "This Mac", kind: .thisMac)])
        var first = FlowSimulation()
        // As the figures come in: the servers first, their vaults later.
        for server in ["a", "b", "c"] { scene.nodes.append(FlowNode(id: server, name: server, kind: .server)) }
        first.show(scene)
        for i in 0..<5 { scene.nodes.append(FlowNode(id: "b\(i)", name: "v", kind: .vault, home: "b")) }
        first.show(scene)
        first.settle()
        var again = FlowSimulation()
        again.resume(scene, layout: first.layout)
        again.show(scene)
        #expect(scene.nodes.allSatisfy { again.nodes[$0.id]!.place == first.nodes[$0.id]!.target && again.nodes[$0.id]!.age == first.nodes[$0.id]!.age })
        // Only the one that came meanwhile arrives; its neighbours may make a little room.
        scene.nodes.append(FlowNode(id: "d", name: "d", kind: .server))
        again.show(scene)
        #expect(first.nodes.allSatisfy { id, was in simd_distance(again.nodes[id]!.target, was.target) < 0.2 && again.nodes[id]!.age == was.age })
        #expect(again.nodes["d"]!.age < first.nodes["a"]!.age)
    }

    /// Worth: catches a node or a name under the words Home writes in the upper left corner.
    @Test(arguments: [(860.0, 640.0), (1150, 760), (1600, 1000)])
    func nothingStandsInTheHostsCorner(width: Double, height: Double) {
        for scene in [FlowScene.previewBusy, .previewCalm, .previewTrouble] {
            var simulation = Self.shown(scene)
            let corner = SIMD2(430 / width, 250 / height)
            simulation.setCorner(corner)
            simulation.setAspect(width / height)
            for (id, state) in simulation.nodes {
                let p = simulation.camera.project(FlowSimulation.world(state.place, state.node.kind))
                let at = SIMD2((p.x + 1) / 2, (1 - p.y) / 2)
                #expect(at.x > corner.x || at.y > corner.y, "\(id)")
                #expect(abs(p.x) < 0.97 && abs(p.y) < 0.95, "\(id)")
            }
        }
    }
}

@Suite struct FlowSceneTests {
    /// Worth: catches a server with dozens of vaults filling the view, and folding away the one that has a problem.
    @Test func condensingKeepsWhatMovesOrNeedsAttention() {
        var scene = RealmLayoutTests.scene(servers: 1, vaults: 30)
        scene.nodes[25].state = .error
        let moving = scene.nodes[29].id, broken = scene.nodes[25].id
        scene.nodes += [FlowNode(id: "b1", name: "B1", kind: .bucket), FlowNode(id: "b2", name: "B2", kind: .bucket)]
        scene.links.append(FlowLink(from: moving, to: "b1", flows: [.init(.uploading, bytesPerSecond: 1_000)]))
        scene.links.append(FlowLink(from: scene.nodes[20].id, to: "b2"))
        let small = scene.condensed(vaultsPerHome: 6)
        let vaults = small.nodes.filter { $0.kind == .vault }
        #expect(vaults.count == 6)
        #expect(vaults.contains { $0.id == moving } && vaults.contains { $0.id == broken })
        #expect(vaults.contains { $0.name == "25 more vaults" && $0.state == .idle })
        #expect(small.nodes.contains { $0.id == "b1" } && !small.nodes.contains { $0.id == "b2" })
        #expect(small.links.allSatisfy { l in small.nodes.contains { $0.id == l.from } && small.nodes.contains { $0.id == l.to } })
        #expect(FlowScene.previewBusy.condensed() == .previewBusy)
    }

    /// Worth: catches a state VoiceOver leaves out: the picture has no other text for it.
    @Test func voiceOverHearsWhatIsWrongAndWhatMoves() {
        let scene = FlowScene.previewTrouble
        #expect(scene.summary(of: "atlas") == "Atlas, server, offline, Offline since 14:02. This Mac to Atlas: not connected")
        #expect(scene.summary(of: "ns-archive") == "Archive, vault, warning, 148 files waiting, on Northstar. Archive to vh-archive: Stalled 4 min, 148 waiting")
        #expect(scene.summary(of: "mac")?.hasPrefix("This Mac, healthy, 2 vaults. This Mac to Northstar: uploading 22") == true)
        #expect(scene.summary(of: "nobody") == nil)
        #expect(scene.nodes.allSatisfy { scene.summary(of: $0.id)?.contains($0.state.words) == true })
    }

    /// Worth: catches a narrow view that hides a transfer or a problem, or loses count of what it folded away.
    @Test func foldingKeepsWhatMovesOrIsWrongAndCountsTheRest() {
        let small = FlowScene.previewTrouble.foldingQuietVaults()
        let ids = Set(small.nodes.map(\.id))
        #expect(ids.isSuperset(of: ["mac", "northstar", "studio", "atlas", "ns-archive", "st-design", "b2-archive", "r2-design"]))
        #expect(ids.isDisjoint(with: ["ns-photos", "ns-more", "aws-photos", "own-ledger", "at-sites"]))
        #expect(small.nodes.first { $0.id == "northstar" }?.detail == "+17 vaults")  // two and the fifteen already folded
        #expect(small.nodes.first { $0.id == "studio" }?.detail == "1 warning")
        #expect(small.links.allSatisfy { ids.contains($0.from) && ids.contains($0.to) })
        let open = FlowScene.previewTrouble.foldingQuietVaults(open: "northstar", keep: ["own-ledger"])
        #expect(open.nodes.filter { $0.home == "northstar" }.count == 4 && open.nodes.contains { $0.id == "own-ledger" })
    }

    @Test func detailGoesInStepsAndDoesNotFlicker() {
        #expect([1440, 1000, 999, 760, 759].map { FlowDetail(width: $0) } == [.full, .full, .names, .names, .folded])
        #expect(FlowDetail(width: 990, now: .full) == .full && FlowDetail(width: 1010, now: .names) == .names)
        #expect(FlowDetail(width: 750, now: .names) == .names && FlowDetail(width: 770, now: .folded) == .folded)
    }
}

@Suite struct FlowPlaybackTests {
    typealias Conditions = FlowPlayback.Conditions

    func mode(moving: Bool = true, _ change: (inout Conditions) -> Void = { _ in }) -> FlowPlayback.Mode {
        var c = Conditions()
        change(&c)
        return FlowPlayback.mode(c, isMoving: moving)
    }

    /// Worth: catches a view that keeps the GPU busy for a window nobody sees, or animates for someone who asked it not to.
    @Test func itPlaysOnlyWhenItMay() {
        #expect(mode() == .playing(framesPerSecond: 60))
        #expect(mode(moving: false) == .playing(framesPerSecond: 30))
        #expect(mode { $0.isVisible = false } == .paused)
        #expect(mode { $0.isWindowActive = false } == .paused)
        #expect(mode { $0.reduceMotion = true } == .still)
        #expect(mode { $0.lowPowerMode = true } == .still)
        #expect(mode { $0.isHot = true } == .still)
        // Behind other windows even a still isn't drawn; in a window that merely isn't in front it is.
        #expect(mode { $0.reduceMotion = true; $0.isVisible = false } == .paused)
        #expect(mode { $0.reduceMotion = true; $0.isWindowActive = false } == .still)
    }

    @Test func aFastDisplayIsUsedOnThePlugOnly() {
        #expect(mode { $0.maximumFramesPerSecond = 120 } == .playing(framesPerSecond: 120))
        #expect(mode { $0.maximumFramesPerSecond = 120; $0.onBattery = true } == .playing(framesPerSecond: 60))
        #expect(mode(moving: false) { $0.maximumFramesPerSecond = 120 } == .playing(framesPerSecond: 30))
    }
}

@Suite struct HeaderArtTests {
    /// Worth: catches a server whose light changes between launches (Swift's own hashing does).
    @Test func aNodeKeepsItsTint() {
        #expect(HeaderArt.Tint(nodeID: "northstar") == HeaderArt.Tint(nodeID: "northstar"))
        let tints = (0..<200).map { HeaderArt.Tint(nodeID: "node-\($0)") }
        #expect(Set(tints).count == HeaderArt.Tint.allCases.count)
    }

    /// Worth: catches a tint picked by eye: every one is as colourful as cyan with its hue turned by the rule, tells itself
    /// from its neighbours and is nowhere near a colour that means something.
    @Test func everyTintFollowsTheRule() {
        let cyan = FlowPalette.oklab(FlowPalette.cyan), hue = atan2(cyan.z, cyan.y)
        let status = [FlowPalette.healthy, FlowPalette.warning, FlowPalette.error].map(FlowPalette.oklab)
        #expect(HeaderArt.Tint.cyan.color == FlowPalette.cyan)
        for tint in HeaderArt.Tint.allCases {
            let c = FlowPalette.oklab(tint.color), turned = remainder(atan2(c.z, c.y) - hue, 2 * .pi) * 180 / .pi
            #expect((cyan.x - 0.15...cyan.x + 0.001).contains(c.x), "\(tint) is \(c.x) bright")
            #expect(abs(turned - tint.degrees) < 0.6, "\(tint)")
            #expect(abs(hypot(c.y, c.z) - hypot(cyan.y, cyan.z)) < 0.003, "\(tint)")
            for s in status { #expect(simd_distance(s, c) > 0.075, "\(tint)") }
            for other in HeaderArt.Tint.allCases where other != tint {
                #expect(simd_distance(FlowPalette.oklab(other.color), c) > 0.025, "\(tint) and \(other)")
            }
        }
    }

    /// Worth: two servers that look alike, which is what the tints are there to prevent.
    @Test func everyPairOfTintsIsToldApart() {
        for (a, b) in [(HeaderArt.Tint.cyan, HeaderArt.Tint.glacier), (.glacier, .fjord), (.fjord, .dusk)] {
            #expect(simd_distance(FlowPalette.oklab(a.color), FlowPalette.oklab(b.color)) > 0.06, "\(a) and \(b)")
        }
    }

    /// Worth: a light that goes round at every poll, at the first look, or for a server that is still away.
    @MainActor @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil)) func theLightGoesRoundOncePerReturn() async throws {
        let renderer = HeaderArtRenderer(gpu: try #require(await FlowGPU.shared.value))
        var art = HeaderArt(state: .offline)
        art.returns = 3
        renderer.show(art)
        #expect(renderer.sweep == nil)
        art.returns = 4
        renderer.show(art)
        #expect(renderer.sweep == nil)
        (art.returns, art.state) = (5, .healthy)
        renderer.show(art)
        #expect(renderer.sweep == 0)
        for _ in 0..<5 { renderer.step(0.1) }
        #expect(abs((renderer.sweep ?? 0) - 0.5 / 0.62) < 0.01)
        art.bytesPerSecond = 9
        renderer.show(art)
        for _ in 0..<2 { renderer.step(0.1) }
        #expect(renderer.sweep == nil)
        renderer.show(art)
        #expect(renderer.sweep == nil)
        // Under Reduce Motion the picture is a still, which settles it.
        art.returns = 6
        renderer.show(art)
        renderer.settle()
        #expect(renderer.sweep == nil)
    }

    /// Worth: catches a ceiling under the words that no longer gives the faintest text 4.5:1.
    @Test func theCeilingUnderWordsLeavesTextReadable() {
        for text in [FlowPalette.textFaint, FlowPalette.textMuted, FlowPalette.text] {
            #expect((FlowPalette.luminance(text) + 0.05) / (HeaderArt.mostLightUnderWords + 0.05) >= 4.5)
        }
        #expect(HeaderArt.mostLightUnderWords > 3 * FlowPalette.luminance(FlowPalette.canvas))
    }
}
