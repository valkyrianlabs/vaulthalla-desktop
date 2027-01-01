import Foundation
package import Metal

/// The device, the compiled pipelines and the shared noise texture: made once per process, off the main thread.
/// Unchecked because Metal's protocols don't all carry `Sendable`; every property is constant and documented as safe to
/// use from any thread.
package final class FlowGPU: @unchecked Sendable {
    package enum Failure: Error { case noDevice, noFunction(String), noTexture }

    package let device: any MTLDevice
    package let queue: any MTLCommandQueue
    let noise: any MTLTexture
    /// The shaders came compiled with the app (`tools/flow/build-shaders.sh`); otherwise they were compiled just now.
    package let shadersAreBuilt: Bool
    /// The file such a library has for this source (`tools/flow/build-shaders.sh --name` prints the same).
    package static var shaderLibraryName: String { FlowShaders.builtName }
    private let pipelines: [Pass: any MTLRenderPipelineState]

    /// `nil` where there is no usable GPU: the views then show the plain canvas.
    package static let shared = Task.detached(priority: .userInitiated) { try? FlowGPU() }

    /// Linear light with room above white; the realm is composed in this.
    static let sceneFormat = MTLPixelFormat.rgba16Float
    /// Smaller and still above white: the backdrop and what spills over.
    static let lightFormat = MTLPixelFormat.rg11b10Float
    package static let outputFormat = MTLPixelFormat.bgra8Unorm
    /// The same sRGB curve carried on above white, for a display that can show it (`extendedSRGB`).
    package static let brightFormat = MTLPixelFormat.rgba16Float

    enum Pass: String, CaseIterable {
        case backdrop, placeBackdrop, plane, pool, ripple, strand, particle, dust, node, moment, label, bright, finish, finishBright, headerArt

        var functions: (vertex: String, fragment: String) {
            switch self {
            case .finishBright: ("fullscreen", "finish")
            case .backdrop, .placeBackdrop, .bright, .finish, .headerArt: ("fullscreen", rawValue)
            default: (rawValue + "Vertex", rawValue + "Fragment")
            }
        }

        var format: MTLPixelFormat {
            switch self {
            case .backdrop, .bright: FlowGPU.lightFormat
            case .finish, .headerArt: FlowGPU.outputFormat
            case .finishBright: FlowGPU.brightFormat
            default: FlowGPU.sceneFormat
            }
        }

        /// Premultiplied "over"; light has no alpha, so it adds.
        var blends: Bool {
            switch self {
            case .plane, .pool, .ripple, .strand, .particle, .dust, .node, .moment, .label: true
            default: false
            }
        }
    }

    package init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw Failure.noDevice }
        self.device = device
        self.queue = queue
        let library: any MTLLibrary
        if let built = FlowShaders.built(for: device) { (library, shadersAreBuilt) = (built, true) } else {
            (library, shadersAreBuilt) = (try device.makeLibrary(source: FlowShaders.source, options: nil), false)
        }
        func function(_ name: String) throws -> any MTLFunction {
            guard let f = library.makeFunction(name: name) else { throw Failure.noFunction(name) }
            return f
        }
        var made: [Pass: any MTLRenderPipelineState] = [:]
        for pass in Pass.allCases {
            let d = MTLRenderPipelineDescriptor()
            d.label = "vhflow.\(pass.rawValue)"
            d.vertexFunction = try function(pass.functions.vertex)
            d.fragmentFunction = try function(pass.functions.fragment)
            let target = d.colorAttachments[0]!
            target.pixelFormat = pass.format
            if pass.blends {
                target.isBlendingEnabled = true
                target.sourceRGBBlendFactor = .one
                target.sourceAlphaBlendFactor = .one
                target.destinationRGBBlendFactor = .oneMinusSourceAlpha
                target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            made[pass] = try device.makeRenderPipelineState(descriptor: d)
        }
        pipelines = made

        let size = 512
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: true)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        let make = try device.makeComputePipelineState(function: function("makeNoise"))
        guard let noise = device.makeTexture(descriptor: d), let buffer = queue.makeCommandBuffer(),
              let compute = buffer.makeComputeCommandEncoder() else { throw Failure.noTexture }
        compute.setComputePipelineState(make)
        compute.setTexture(noise, index: 0)
        compute.dispatchThreads(MTLSize(width: size, height: size, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        compute.endEncoding()
        if let blit = buffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: noise)
            blit.endEncoding()
        }
        buffer.commit()
        self.noise = noise
    }

    func pipeline(_ pass: Pass) -> any MTLRenderPipelineState { pipelines[pass]! }

    func target(_ width: Int, _ height: Int, _ format: MTLPixelFormat, write: Bool = false) -> (any MTLTexture)? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(width, 1), height: max(height, 1), mipmapped: false)
        d.usage = write ? [.renderTarget, .shaderRead, .shaderWrite] : [.renderTarget, .shaderRead]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    /// What a drawable is: GPU memory only, for measuring.
    package func target(width: Int, height: Int) -> (any MTLTexture)? { target(width, height, Self.outputFormat) }

    /// A texture whose pixels can be read back, for the offscreen renders.
    package func readableTarget(width: Int, height: Int, bright: Bool = false) -> (any MTLTexture)? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: bright ? Self.brightFormat : Self.outputFormat, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)
    }
}

extension MTLCommandBuffer {
    /// One render pass into `texture`.
    func pass(_ label: String, into texture: any MTLTexture, clear: Bool = false, _ draw: (any MTLRenderCommandEncoder) -> Void) {
        let d = MTLRenderPassDescriptor()
        d.colorAttachments[0].texture = texture
        d.colorAttachments[0].loadAction = clear ? .clear : .dontCare
        d.colorAttachments[0].storeAction = .store
        guard let encoder = makeRenderCommandEncoder(descriptor: d) else { return }
        encoder.label = label
        draw(encoder)
        encoder.endEncoding()
    }
}
