import Foundation
package import Metal
import MetalPerformanceShaders
import simd

/// Draws the realm: what its floor reflects, one pass in linear light (backdrop, plane, strands, particles, nodes, what just
/// happened, words), the spill of what is bright through Metal Performance Shaders' blurs, and one pass to the screen. Used by ``FlowView`` and, offscreen, by
/// `vhflow-render`.
@MainActor
package final class FlowRenderer {
    struct Frame { var matrix: simd_float4x4, right, up, size, lens, pointer, look: SIMD4<Float> }
    struct Glyph { var place, box, uv, color: SIMD4<Float> }
    struct Finish { var bloom, range: SIMD4<Float> }

    private let gpu: FlowGPU
    private(set) var simulation = FlowSimulation()
    private let words = FlowWords()
    private var targets: Targets?
    private var buffers: [Slot: [(any MTLBuffer)?]] = [:]
    private var turn = 0
    /// How many frames the GPU may be behind; the buffers rotate with it.
    static let inFlight = 3
    /// The light that spills over; off only to measure what it costs.
    package var hasBloom = true
    package var showsLabels = true
    package var hasMirror = true
    private var governor = FlowQuality()
    var quality: FlowQuality.Level { governor.level }
    func drew(in seconds: Double, rate: Int) -> Bool { governor.drew(in: seconds, rate: rate) }
    func framesPerSecond(_ wanted: Int) -> Int { quality.framesPerSecond(wanted) }
    var pixelScale: Double { quality.scale }
    var debugNote: String { ", \(quality), \(simulation.events.playing.count) events" }
    package var look = FlowLook() {
        didSet {
            guard look != oldValue else { return }
            simulation.dimmest = look.dimmest
            words.increasesContrast = look.increasesContrast
        }
    }

    private enum Slot { case nodes, links, glyphs, moments }

    private struct Targets {
        var width: Int, height: Int
        var scene, backdrop: any MTLTexture
        /// A quarter, an eighth, a sixteenth and a thirty-second of the size: what is bright, then blurred.
        var bright, blurred: [any MTLTexture]
        /// A quarter of the size: the realm seen in its floor, then softened.
        var mirror, mirrored: any MTLTexture
    }

    // Light spreads by four wide Gaussians, each on a smaller image. MPS picks the kernel for the GPU at hand and
    // works in tile memory; a hand-written separable blur of these widths would take six more passes to maintain.
    private let blurs: [MPSImageGaussianBlur]
    private let halve: MPSImageBilinearScale
    private let soften: MPSImageGaussianBlur

    package init(gpu: FlowGPU) {
        self.gpu = gpu
        blurs = [Float(2.6), 4.2, 6.5, 6.0].map { sigma in
            let blur = MPSImageGaussianBlur(device: gpu.device, sigma: sigma)
            blur.edgeMode = .clamp
            return blur
        }
        halve = MPSImageBilinearScale(device: gpu.device)
        soften = MPSImageGaussianBlur(device: gpu.device, sigma: 4.5)
        soften.edgeMode = .clamp
    }

    // MARK: Input

    package func show(_ scene: FlowScene) { simulation.show(scene) }

    package func step(_ elapsed: Double) {
        words.isSettled = false
        simulation.step(elapsed)
        words.step(min(max(elapsed, 0), 0.1))
    }

    /// The composed still: everything in place, particles resting where their flow is.
    package func settle() {
        simulation.settle()
        words.isSettled = true
        words.settle()
    }

    /// What just happened, each shown once.
    package func play(_ events: [FlowEvent]) { simulation.play(events) }
    #if DEBUG
    func holdEvents(at age: Double) { simulation.events.hold = age }
    #endif
    /// A picture that holds still says what happened until this.
    var showsEventsAtRest: Bool { simulation.events.isResting }
    func dismissEvents() { simulation.dismissEvents() }
    /// 0 to 1 from the top left, `nil` once it left.
    package func point(at place: SIMD2<Double>?) { simulation.point(at: place) }

    /// The view's size in points: what is too much for its width folds away.
    package func resize(width: Double, height: Double) {
        guard width > 0, height > 0 else { return }
        simulation.setWidth(width)
        // The corner first: a view that changes size rests at once, a corner that grows moves the camera gently.
        simulation.setCorner(corner / SIMD2(width, height))
        simulation.setAspect(width / height)
        simulation.setCover(cover.map { .init($0, in: CGSize(width: width, height: height)) })
    }

    /// The upper left part of the view, in points, that the host writes in: the realm keeps out of it.
    package var corner = SIMD2<Double>.zero

    /// What the host laid over the view, in points from the top left.
    var cover: CGRect?

    var isMoving: Bool { simulation.isMoving || words.isMoving }

    // Points are 0 to 1 from the view's top left.
    func recall(_ layout: RealmLayout) { simulation.recall(layout) }
    func recall(_ names: FlowWords.Usual) { words.recall(names) }
    var names: FlowWords.Usual { words.usual }
    /// The names found sides worth keeping.
    var onNames: (() -> Void)?
    package func node(at point: SIMD2<Double>) -> FlowNode.ID? { simulation.node(at: point) }
    package func hover(_ id: FlowNode.ID?) { simulation.hover(id) }
    package func select(_ id: FlowNode.ID?) { simulation.select(id) }
    package func focus(on id: FlowNode.ID?) { simulation.focus(on: id) }
    package func zoom(by factor: Double, at point: SIMD2<Double>) -> Bool { simulation.zoom(by: factor, at: point) }
    func pan(by delta: SIMD2<Double>) -> Bool { simulation.pan(by: delta) }
    func resume(_ before: FlowScene, layout: RealmLayout) { simulation.resume(before, layout: layout) }
    func resetZoom() { simulation.resetZoom() }

    // MARK: Drawing

    /// Encodes one frame into `output`. `scale` is pixels per point. `headroom` is how far above SDR white the output may
    /// go (1: not at all); above 1, `output` is `FlowGPU.brightFormat`.
    package func draw(into output: any MTLTexture, scale: Double, headroom: Double = 1, commands: any MTLCommandBuffer) {
        let width = output.width, height = output.height, top = FlowRange.top(headroom)
        resize(width: Double(width) / scale, height: Double(height) / scale)
        guard let t = targets(width, height) else { return }
        turn = (turn + 1) % Self.inFlight

        let scene = simulation.instances(), camera = simulation.camera, basis = camera.basis
        let lit = simulation.nodes.isEmpty ? 1 : simulation.nodes.values.map(\.light).reduce(0, +) / Double(simulation.nodes.count)
        let moving = FlowRate.intensity(simulation.scene.bytesPerSecond)
        var frame = Frame(
            matrix: camera.matrix,
            right: SIMD4(SIMD3<Float>(basis.right), Float(simulation.time)), up: SIMD4(SIMD3<Float>(basis.up), Float(moving)),
            size: SIMD4(Float(width), Float(height), Float(FlowRange.glow(top)), Float(scale)),
            lens: SIMD4(Float(Double(height) / 2 / tan(FlowCamera.fieldOfView / 2)), Float(lit), Float(width) / Float(height), Float(camera.distance)),
            pointer: SIMD4(Float((simulation.pointer ?? lastPointer).x) * Float(width), Float((simulation.pointer ?? lastPointer).y) * Float(height),
                           Float(simulation.presence), Float(150 * scale)),
            look: SIMD4(Float(look.mist), Float(look.lines), 0, 0))
        if let pointer = simulation.pointer { lastPointer = pointer }
        let reflects = hasMirror && quality.hasMirror && look.hasMirror
        let glyphs = showsLabels ? self.words.glyphs(simulation, scene, width: width, height: height, scale: scale, gpu: gpu, commands: commands) : []
        let nodes = buffer(.nodes, scene.nodes), links = buffer(.links, scene.links), words = buffer(.glyphs, glyphs)
        if showsLabels, self.words.keepSides(simulation) { onNames?() }
        let moments = buffer(.moments, scene.moments)
        if reflects, let links, !scene.links.isEmpty {
            reflect(frame, scene, links: links, nodes: nodes, t, scale: scale, commands: commands)
            frame.look.z = 0.12
        }

        commands.pass("backdrop", into: t.backdrop) { e in
            e.setRenderPipelineState(gpu.pipeline(.backdrop))
            e.setFragmentBytes(&frame, length: MemoryLayout<Frame>.stride, index: 0)
            e.setFragmentTexture(gpu.noise, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        commands.pass("realm", into: t.scene) { e in
            e.setRenderPipelineState(gpu.pipeline(.placeBackdrop))
            e.setFragmentTexture(t.backdrop, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

            e.setVertexBytes(&frame, length: MemoryLayout<Frame>.stride, index: 0)
            e.setFragmentBytes(&frame, length: MemoryLayout<Frame>.stride, index: 0)
            e.setFragmentTexture(gpu.noise, index: 0)
            e.setFragmentTexture(t.mirrored, index: 1)
            e.setRenderPipelineState(gpu.pipeline(.plane))
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            if let nodes, !scene.ids.isEmpty {
                e.setRenderPipelineState(gpu.pipeline(.pool))
                e.setVertexBuffer(nodes, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.ids.count)
            }
            if let moments {
                e.setRenderPipelineState(gpu.pipeline(.ripple))
                e.setVertexBuffer(moments, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.moments.count)
            }
            if let links, !scene.links.isEmpty { streams(e, scene, links: links, dust: quality.dust * Self.room(Double(height) / scale)) }
            if let nodes {
                e.setRenderPipelineState(gpu.pipeline(.node))
                e.setVertexBuffer(nodes, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.nodes.count)
            }
            if let moments {
                e.setRenderPipelineState(gpu.pipeline(.moment))
                e.setVertexBuffer(moments, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.moments.count)
            }
            if let words, let atlas = self.words.texture {
                e.setRenderPipelineState(gpu.pipeline(.label))
                e.setVertexBuffer(words, offset: 0, index: 1)
                e.setFragmentTexture(atlas, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: glyphs.count)
            }
        }
        if hasBloom {
            commands.pass("bright", into: t.bright[0]) { e in
                e.setRenderPipelineState(gpu.pipeline(.bright))
                e.setFragmentTexture(t.scene, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            for i in blurs.indices {
                if i > 0 { halve.encode(commandBuffer: commands, sourceTexture: t.blurred[i - 1], destinationTexture: t.bright[i]) }
                blurs[i].encode(commandBuffer: commands, sourceTexture: t.bright[i], destinationTexture: t.blurred[i])
            }
        }
        let haze = Float(look.haze)
        var finish = Finish(bloom: hasBloom ? SIMD4(0.32, 0.26, 0.20, 0.10) * haze : .zero,
                            range: SIMD4(Float(top), Float(simulation.time), Float(width) / Float(height), hasBloom ? 0.42 * Float(look.mist) : 0))
        commands.pass("finish", into: output) { e in
            e.setRenderPipelineState(gpu.pipeline(output.pixelFormat == FlowGPU.brightFormat ? .finishBright : .finish))
            e.setFragmentBytes(&finish, length: MemoryLayout<Finish>.stride, index: 0)
            for (i, texture) in [t.scene, t.blurred[0], t.blurred[1], t.blurred[2], gpu.noise, t.blurred[3]].enumerated() {
                e.setFragmentTexture(texture, index: i)
            }
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    /// Particles keep their size in points, the realm doesn't: a small window has room for fewer before a stream is one white band.
    private static func room(_ height: Double) -> Double { min(max(pow(height / 900, 1.5), 0.3), 1) }

    private var lastPointer = SIMD2<Double>(0.5, 0.5)

    /// The strands, and what travels on them.
    private func streams(_ e: any MTLRenderCommandEncoder, _ scene: FlowSimulation.Instances, links: any MTLBuffer, dust: Double) {
        e.setRenderPipelineState(gpu.pipeline(.strand))
        e.setVertexBuffer(links, offset: 0, index: 1)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 98, instanceCount: scene.links.count)
        if scene.flows.contains(where: { $0.extra.w > 0 }) {
            e.setRenderPipelineState(gpu.pipeline(.dust))
            e.setVertexTexture(gpu.noise, index: 0)
            for var flow in scene.flows where flow.extra.w > 0 {
                flow.extra.w *= Float(dust)
                e.setVertexBytes(&flow, length: MemoryLayout<FlowSimulation.FlowInstance>.stride, index: 2)
                e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: Int(flow.extra.w.rounded(.up)))
            }
        }
        e.setRenderPipelineState(gpu.pipeline(.particle))
        for var flow in scene.flows {
            let count = Int(flow.params.y.rounded(.up))
            guard count > 0 else { continue }
            e.setVertexBytes(&flow, length: MemoryLayout<FlowSimulation.FlowInstance>.stride, index: 2)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 26, instanceCount: count)
        }
    }

    /// The bridges and the nodes as the dark floor shows them: the same draws from below it, at a quarter of the size.
    private func reflect(_ frame: Frame, _ scene: FlowSimulation.Instances, links: any MTLBuffer, nodes: (any MTLBuffer)?, _ t: Targets, scale: Double,
                         commands: any MTLCommandBuffer) {
        var below = frame
        let floor: Float = -0.15
        below.matrix = frame.matrix * simd_float4x4(rows: [SIMD4(1, 0, 0, 0), SIMD4(0, -1, 0, 2 * floor), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)])
        let part = Float(t.mirror.height) / frame.size.y
        below.size = SIMD4(Float(t.mirror.width), Float(t.mirror.height), 1, Float(scale) * part)
        below.lens.x *= part
        below.pointer *= SIMD4(part, part, 1, part)
        commands.pass("mirror", into: t.mirror, clear: true) { e in
            e.setVertexBytes(&below, length: MemoryLayout<Frame>.stride, index: 0)
            e.setFragmentBytes(&below, length: MemoryLayout<Frame>.stride, index: 0)
            e.setFragmentTexture(gpu.noise, index: 0)
            streams(e, scene, links: links, dust: 0.25 * Self.room(Double(frame.size.y) / scale))
            if let nodes {
                e.setRenderPipelineState(gpu.pipeline(.node))
                e.setVertexBuffer(nodes, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.nodes.count)
            }
        }
        soften.encode(commandBuffer: commands, sourceTexture: t.mirror, destinationTexture: t.mirrored)
    }

    // MARK: Memory

    private func targets(_ width: Int, _ height: Int) -> Targets? {
        if let t = targets, t.width == width, t.height == height { return t }
        func small(_ by: Int, _ format: MTLPixelFormat, write: Bool) -> (any MTLTexture)? {
            gpu.target((width + by - 1) / by, (height + by - 1) / by, format, write: write)
        }
        guard let scene = gpu.target(width, height, FlowGPU.sceneFormat), let backdrop = small(4, FlowGPU.lightFormat, write: false) else { return nil }
        let bright = [4, 8, 16, 32].compactMap { small($0, FlowGPU.lightFormat, write: true) }
        let blurred = [4, 8, 16, 32].compactMap { small($0, FlowGPU.lightFormat, write: true) }
        guard bright.count == 4, blurred.count == 4, let mirror = small(4, FlowGPU.sceneFormat, write: false),
              let mirrored = small(4, FlowGPU.sceneFormat, write: true) else { return nil }
        targets = Targets(width: width, height: height, scene: scene, backdrop: backdrop, bright: bright, blurred: blurred, mirror: mirror, mirrored: mirrored)
        return targets
    }

    /// This frame's buffer for `values`, grown when they no longer fit.
    private func buffer<T>(_ slot: Slot, _ values: [T]) -> (any MTLBuffer)? {
        guard !values.isEmpty else { return nil }
        let length = values.count * MemoryLayout<T>.stride
        var ring = buffers[slot] ?? Array(repeating: nil, count: Self.inFlight)
        if (ring[turn]?.length ?? 0) < length { ring[turn] = gpu.device.makeBuffer(length: length * 2, options: .storageModeShared) }
        buffers[slot] = ring
        guard let buffer = ring[turn] else { return nil }
        values.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: length) }
        return buffer
    }
}
