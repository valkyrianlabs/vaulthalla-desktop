package import CoreGraphics
import Foundation
package import Metal
import MetalKit
import simd

/// Draws a page header's backdrop: one full-screen triangle, no targets of its own.
@MainActor
package final class HeaderArtRenderer {
    struct Header { var size, tint, mood, alarm, art, falls, words, limit: SIMD4<Float> }

    private let gpu: FlowGPU
    private var plate: (any MTLTexture)?
    private var time = 0.0
    private var art = HeaderArt()
    private var tint = HeaderArt.Tint.cyan.color
    private var life = 1.0, activity = 0.0, alarm = 0.0, alarmColor = FlowPalette.warning, breathing = 1.0
    private var hasShown = false
    /// How far the light has come round the ring, 0 to 1; nil while there is none.
    private(set) var sweep: Double?
    /// What a change of state takes and one way round the ring: the long one of the app's motion tokens.
    static let change = 0.62
    /// 0 at rest, 1 when the header has collapsed: the picture lags behind the page.
    package var scroll = 0.0

    package init(gpu: FlowGPU) { self.gpu = gpu }

    /// The pictures already on the GPU. The app has a few and keeps them, and every page header shows one: uploading it
    /// again on each visit would cost a frame or two.
    private static var plates: [ObjectIdentifier: (image: CGImage, texture: any MTLTexture)] = [:]

    /// The picture, or `nil` for the drawn realm. The app decodes it once and passes it in.
    package func setPlate(_ image: CGImage?) {
        guard let image else { plate = nil; return }
        if let ready = Self.plates[ObjectIdentifier(image)] { plate = ready.texture; return }
        defer { if let plate { Self.plates[ObjectIdentifier(image)] = (image, plate) } }
        let loader = MTKTextureLoader(device: gpu.device)
        plate = try? loader.newTexture(cgImage: image, options: [
            .SRGB: true, .generateMipmaps: true, .allocateMipmaps: true,
            .textureUsage: MTLTextureUsage.shaderRead.rawValue, .textureStorageMode: MTLStorageMode.private.rawValue,
        ])
    }

    package func show(_ art: HeaderArt) {
        if hasShown, art.returns > self.art.returns, art.state != .offline, art.state != .unknown { sweep = 0 }
        self.art = art
        if !hasShown { hasShown = true; settle() }
    }

    package func step(_ elapsed: Double) {
        let dt = min(max(elapsed, 0), 0.1)
        // Offline, the mist comes to rest too.
        time += dt * life
        // All but a twentieth of it by then.
        ease(1 - exp(-dt * 3 / Self.change))
        sweep = sweep.flatMap { $0 + dt / Self.change < 1 ? $0 + dt / Self.change : nil }
    }

    package func settle() {
        ease(1)
        sweep = nil
    }

    var isEasing: Bool {
        let goal = goal
        return abs(goal.life - life) > 0.005 || abs(goal.alarm - alarm) > 0.005 || abs(goal.activity - activity) > 0.005
            || simd_distance(art.tint.color, tint) > 0.005
    }

    private var goal: (life: Double, alarm: Double, activity: Double, breathing: Double) {
        let activity = FlowRate.intensity(art.bytesPerSecond)
        return switch art.state {
        case .healthy: (1, 0, activity, 1)
        case .idle: (0.86, 0, activity, 1)
        case .warning: (0.90, 0.6, activity, 0)
        case .error: (0.72, 1, activity, 0)
        case .unknown: (0.45, 0, 0, 0)
        case .offline: (0, 0, 0, 0)
        }
    }

    private func ease(_ k: Double) {
        let goal = goal
        life += (goal.life - life) * k
        alarm += (goal.alarm - alarm) * k
        activity += (goal.activity - activity) * k
        breathing += (goal.breathing - breathing) * k
        tint += (art.tint.color - tint) * Float(k)
        if goal.alarm > 0 { alarmColor += (FlowPalette.color(art.state) - alarmColor) * Float(k) }
    }

    package func draw(into output: any MTLTexture, scale: Double, commands: any MTLCommandBuffer) {
        let breath = 0.5 + 0.5 * sin(time * 2 * .pi / 6) * breathing, falls = art.plate.falls
        let ratio = plate.map { Float($0.width) / Float($0.height) } ?? 3
        var header = Header(
            size: SIMD4(Float(output.width), Float(output.height), Float(time), Float(scale)),
            tint: SIMD4(tint, 1), mood: SIMD4(Float(life), Float(activity), Float(alarm), plate == nil ? 0 : 1),
            alarm: SIMD4(alarmColor, Float(breath)),
            art: SIMD4(ratio, Float(art.plate.focus.x), Float(art.plate.focus.y), Float(scroll)),
            falls: SIMD4(Float(falls.minX), Float(falls.minY), Float(falls.maxX), Float(falls.maxY)),
            words: SIMD4(Float(art.words.minX), Float(art.words.minY), Float(art.words.maxX), Float(art.words.maxY)),
            limit: SIMD4(Float(HeaderArt.mostLightUnderWords), Float(sweep ?? -1), Float(art.plate.ring), 0))
        commands.pass("header", into: output) { e in
            e.setRenderPipelineState(gpu.pipeline(.headerArt))
            e.setFragmentBytes(&header, length: MemoryLayout<Header>.stride, index: 0)
            e.setFragmentTexture(plate ?? gpu.noise, index: 0)
            e.setFragmentTexture(gpu.noise, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }
}
