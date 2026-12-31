import Foundation
package import Metal
import MetalPerformanceShaders
import simd

/// Draws the realm: one pass in linear light (backdrop, plane, strands, particles, nodes, words), the spill of what is
/// bright through Metal Performance Shaders' blurs, and one pass to the screen. Used by ``FlowView`` and, offscreen, by
/// `vhflow-render`.
@MainActor
package final class FlowRenderer {
    struct Frame { var matrix: simd_float4x4, right, up, size, lens: SIMD4<Float> }
    struct Glyph { var place, box, uv, color: SIMD4<Float> }
    struct Finish { var bloom, range: SIMD4<Float> }

    private let gpu: FlowGPU
    private var simulation = FlowSimulation()
    private let labels = FlowLabels()
    private var targets: Targets?
    private var buffers: [Slot: [(any MTLBuffer)?]] = [:]
    private var turn = 0
    /// How many frames the GPU may be behind; the buffers rotate with it.
    static let inFlight = 3
    /// The light that spills over; off only to measure what it costs.
    package var hasBloom = true
    package var showsLabels = true

    private enum Slot { case nodes, links, glyphs }

    private struct Targets {
        var width: Int, height: Int
        var scene, backdrop: any MTLTexture
        /// A quarter, an eighth and a sixteenth of the size: what is bright, then blurred.
        var bright, blurred: [any MTLTexture]
    }

    // Light spreads by three wide Gaussians, each on a smaller image. MPS picks the kernel for the GPU at hand and
    // works in tile memory; a hand-written separable blur of these widths would take six more passes to maintain.
    private let blurs: [MPSImageGaussianBlur]
    private let halve: MPSImageBilinearScale

    package init(gpu: FlowGPU) {
        self.gpu = gpu
        blurs = [Float(2.6), 4.2, 6.5].map { sigma in
            let blur = MPSImageGaussianBlur(device: gpu.device, sigma: sigma)
            blur.edgeMode = .clamp
            return blur
        }
        halve = MPSImageBilinearScale(device: gpu.device)
    }

    // MARK: Input

    package func show(_ scene: FlowScene) {
        simulation.show(scene)
        sidesAreStale = true
    }
    package func step(_ elapsed: Double) { simulation.step(elapsed) }
    /// The composed still: everything in place, particles resting where their flow is.
    package func settle() { simulation.settle() }
    var isMoving: Bool { simulation.isMoving }
    func node(at point: SIMD2<Double>) -> String? { simulation.node(at: point) }

    // MARK: Drawing

    /// Encodes one frame into `output`. `scale` is pixels per point.
    package func draw(into output: any MTLTexture, scale: Double, commands: any MTLCommandBuffer) {
        let width = output.width, height = output.height
        simulation.setAspect(Double(width) / Double(max(height, 1)))
        guard let t = targets(width, height) else { return }
        turn = (turn + 1) % Self.inFlight

        let scene = simulation.instances(), camera = simulation.camera, basis = camera.basis
        let lit = simulation.nodes.isEmpty ? 1 : simulation.nodes.values.map(\.light).reduce(0, +) / Double(simulation.nodes.count)
        let moving = FlowRate.intensity(simulation.scene.bytesPerSecond)
        var frame = Frame(
            matrix: camera.matrix,
            right: SIMD4(SIMD3<Float>(basis.right), Float(simulation.time)), up: SIMD4(SIMD3<Float>(basis.up), Float(moving)),
            size: SIMD4(Float(width), Float(height), 0, Float(scale)),
            lens: SIMD4(Float(Double(height) / 2 / tan(FlowCamera.fieldOfView / 2)), Float(lit), Float(width) / Float(height), 0))
        let glyphs = showsLabels ? glyphs(scene, scale: scale, commands: commands) : []
        let nodes = buffer(.nodes, scene.nodes), links = buffer(.links, scene.links), words = buffer(.glyphs, glyphs)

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
            e.setRenderPipelineState(gpu.pipeline(.plane))
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            if let nodes, !scene.ids.isEmpty {
                e.setRenderPipelineState(gpu.pipeline(.pool))
                e.setVertexBuffer(nodes, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.ids.count)
            }
            if let links, !scene.links.isEmpty {
                e.setRenderPipelineState(gpu.pipeline(.strand))
                e.setVertexBuffer(links, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 98, instanceCount: scene.links.count)
                e.setRenderPipelineState(gpu.pipeline(.particle))
                for var flow in scene.flows {
                    let count = Int(flow.params.y.rounded(.up))
                    guard count > 0 else { continue }
                    e.setVertexBytes(&flow, length: MemoryLayout<FlowSimulation.FlowInstance>.stride, index: 2)
                    e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 26, instanceCount: count)
                }
            }
            if let nodes {
                e.setRenderPipelineState(gpu.pipeline(.node))
                e.setVertexBuffer(nodes, offset: 0, index: 1)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.nodes.count)
            }
            if let words, let atlas = labels.texture {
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
        var finish = Finish(bloom: hasBloom ? SIMD4(0.32, 0.26, 0.22, 0) : .zero, range: SIMD4(1, 0, 0, 0))
        commands.pass("finish", into: output) { e in
            e.setRenderPipelineState(gpu.pipeline(.finish))
            e.setFragmentBytes(&finish, length: MemoryLayout<Finish>.stride, index: 0)
            for (i, texture) in [t.scene, t.blurred[0], t.blurred[1], t.blurred[2], gpu.noise].enumerated() {
                e.setFragmentTexture(texture, index: i)
            }
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    // MARK: Words

    private func glyphs(_ scene: FlowSimulation.Instances, scale: Double, commands: any MTLCommandBuffer) -> [Glyph] {
        struct Word { var key: FlowLabels.Key, place: SIMD4<Float>, lines: Double, beside: SIMD2<Float>? = nil, clear = 14.0, color: SIMD4<Float> }
        var words: [Word] = []
        let isSmall = Double(targets?.width ?? 0) / scale < 1_000
        for (id, instance) in zip(scene.ids, scene.nodes) {
            guard let state = simulation.nodes[id] else { continue }
            let node = state.node, present = instance.extra.x, big = node.kind == .thisMac || node.kind == .server
            let dim = node.state == .offline || node.state == .unknown
            // The name hangs under the ring, by as much as the ring is tall there.
            let reach: Float = node.kind == .thisMac ? 1.46 : node.kind == .server ? 1.28 : 1.12
            let place = SIMD4(instance.place.x, instance.place.y, instance.place.z, instance.place.w * reach)
            let name = big ? FlowPalette.text : mix(FlowPalette.text, FlowPalette.textMuted, t: 0.35)
            words.append(Word(key: .init(text: node.name, style: big ? .title : .name), place: place, lines: 0,
                              color: SIMD4(dim ? FlowPalette.textFaint : name, present)))
            // A small view keeps the second line for servers and for what needs attention.
            let quiet = !big && node.state != .warning && node.state != .error
            if let detail = node.detail, !detail.isEmpty, !(quiet && isSmall) {
                let tone = node.state == .warning || node.state == .error ? FlowPalette.color(node.state) : FlowPalette.textFaint
                words.append(Word(key: .init(text: detail, style: .detail), place: place, lines: big ? 18 : 15.5, color: SIMD4(tone, present)))
            }
        }
        for (link, at, ahead, present) in scene.notes {
            let place = SIMD3<Float>(at)
            // Words stand beside the strand, on the side that is free (`chooseSides`).
            let a = simulation.camera.project(at), b = simulation.camera.project(ahead), aspect = simulation.camera.aspect
            var across = simd_normalize(SIMD2(b.y - a.y, (b.x - a.x) * aspect) + SIMD2(1e-9, 0))  // y down
            if (across.y > 0) != sides[link.id, default: false] { across = -across }
            if let note = link.note, link.state != .connected {
                let tone = link.state == .stalled ? FlowPalette.warning : link.state == .failing ? FlowPalette.error : FlowPalette.textFaint
                words.append(Word(key: .init(text: note, style: .note), place: SIMD4(place, 0), lines: 0,
                                  beside: SIMD2<Float>(across), clear: 25, color: SIMD4(tone, Float(present))))
            } else if link.bytesPerSecond >= 1_000_000 {
                // Figures only where much moves; the rest is one hover or click away in the app.
                words.append(Word(key: .init(text: FlowRate.text(link.bytesPerSecond), style: .note), place: SIMD4(place, 0), lines: 0,
                                  beside: SIMD2<Float>(across), color: SIMD4(FlowPalette.cyanLight, Float(present))))
            }
        }
        labels.prepare(Set(words.map(\.key)), scale: CGFloat(scale), gpu: gpu, commands: commands)
        if sidesAreStale { chooseSides(scene, scale: scale) }
        let margin = Float(FlowLabels.margin * scale)
        return words.compactMap { word in
            guard let entry = labels.entries[word.key] else { return nil }
            if let across = word.beside {
                let half = entry.size / 2, clear = Float(word.clear * scale) + abs(across.x) * (half.x - margin) + abs(across.y) * (half.y - margin)
                let center = across * clear
                return Glyph(place: word.place, box: SIMD4(lowHalf: center - half, highHalf: entry.size), uv: entry.uv, color: word.color)
            }
            let top = Float(word.lines * scale) - margin + Float(3 * scale)
            return Glyph(place: word.place, box: SIMD4(-entry.size.x / 2, top, entry.size.x, entry.size.y), uv: entry.uv, color: word.color)
        }
    }

    /// Which links carry their words on the lower side, because a node or its name stands on the upper one. Chosen once
    /// per scene, not per frame: words that changed sides while the camera drifts would be motion that means nothing.
    private var sides: [String: Bool] = [:]
    private var sidesAreStale = true

    private func chooseSides(_ scene: FlowSimulation.Instances, scale: Double) {
        sidesAreStale = false
        let camera = simulation.camera, half = SIMD2(Double(targets?.width ?? 1), Double(targets?.height ?? 1)) / 2 / scale
        let lens = half.y / tan(FlowCamera.fieldOfView / 2)
        func onScreen(_ p: SIMD3<Double>) -> (at: SIMD2<Double>, depth: Double) {
            let c = camera.project(p)
            return (SIMD2(c.x + 1, 1 - c.y) * half, c.z)
        }
        // Each node with its name, as one box, in points.
        let taken: [(center: SIMD2<Double>, half: SIMD2<Double>)] = zip(scene.ids, scene.nodes).map { _, node in
            let (at, depth) = onScreen(SIMD3(Double(node.place.x), Double(node.place.y), Double(node.place.z)))
            let reach = Double(node.place.w) * 1.1 / depth * lens
            return (at + SIMD2(0, 18), SIMD2(max(reach, 46), reach + 20))
        }
        for (link, at, ahead, _) in scene.notes {
            let a = onScreen(at).at, b = onScreen(ahead).at
            var across = simd_normalize(SIMD2(a.y - b.y, b.x - a.x) + SIMD2(1e-9, 0))
            if across.y > 0 { across = -across }
            func overlap(_ side: Double) -> Double {
                let center = a + across * side * ((link.state == .connected ? 20 : 32) + abs(across.x) * 34)
                return taken.reduce(0) { sum, box in
                    let over = box.half + SIMD2(38, 8) - abs(center - box.center)
                    return over.x > 0 && over.y > 0 ? sum + over.x * over.y : sum
                }
            }
            sides[link.id] = overlap(-1) + 15 < overlap(1)
        }
    }

    // MARK: Memory

    private func targets(_ width: Int, _ height: Int) -> Targets? {
        if let t = targets, t.width == width, t.height == height { return t }
        func small(_ by: Int, _ format: MTLPixelFormat, write: Bool) -> (any MTLTexture)? {
            gpu.target((width + by - 1) / by, (height + by - 1) / by, format, write: write)
        }
        guard let scene = gpu.target(width, height, FlowGPU.sceneFormat), let backdrop = small(4, FlowGPU.lightFormat, write: false) else { return nil }
        let bright = [4, 8, 16].compactMap { small($0, FlowGPU.lightFormat, write: true) }
        let blurred = [4, 8, 16].compactMap { small($0, FlowGPU.lightFormat, write: true) }
        guard bright.count == 3, blurred.count == 3 else { return nil }
        sidesAreStale = true
        targets = Targets(width: width, height: height, scene: scene, backdrop: backdrop, bright: bright, blurred: blurred)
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
