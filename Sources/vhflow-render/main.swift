import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import VHFlow

// Renders VHFlow's preview scenes offscreen: no window, no app.
//
//   vhflow-render <folder> [--only name] [--size 1440x900] [--scale 2] [--plates folder] [--movies] [--measure]

struct Options {
    var folder = URL(filePath: ".")
    var only: String?
    var width = 1440, height = 900
    var scale = 2.0
    var plates: URL?
    var movies = false, measure = false

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        func value(_ name: String) throws -> String {
            guard let v = rest.popFirst() else { throw Problem("\(name) needs a value") }
            return v
        }
        var named = false
        while let a = rest.popFirst() {
            switch a {
            case "--only": only = try value(a)
            case "--size":
                let parts = try value(a).split(separator: "x").compactMap { Int($0) }
                guard parts.count == 2, parts.allSatisfy({ $0 > 0 }) else { throw Problem("--size is WIDTHxHEIGHT in points") }
                (width, height) = (parts[0], parts[1])
            case "--scale":
                guard let s = Double(try value(a)), s > 0 else { throw Problem("--scale is a number above 0") }
                scale = s
            case "--plates": plates = URL(filePath: try value(a))
            case "--movies": movies = true
            case "--measure": measure = true
            default:
                guard !named, !a.hasPrefix("-") else { throw Problem("unknown argument \(a)") }
                (folder, named) = (URL(filePath: a), true)
            }
        }
    }
}

struct Problem: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

@MainActor
struct Tool {
    let options: Options
    let gpu: FlowGPU

    typealias Draw = @MainActor (any MTLTexture, any MTLCommandBuffer) -> Void

    func run() async throws {
        try FileManager.default.createDirectory(at: options.folder, withIntermediateDirectories: true)
        let scenes: [(String, FlowScene)] = [("calm", .previewCalm), ("busy", .previewBusy), ("trouble", .previewTrouble)]
        for (name, scene) in scenes {
            if wants("realm-\(name)") {
                let renderer = realm(scene, seconds: 21)
                try still("realm-\(name)", size: realmSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
            }
            if options.measure { try measureRealm(name, scene) }
        }
        if wants("realm-reduce-motion") {
            let renderer = FlowRenderer(gpu: gpu)
            renderer.show(.previewBusy)
            renderer.settle()
            try still("realm-reduce-motion", size: realmSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
        }

        let gate = try plate("Midnight Gate.png"), crossing = try plate("The Crossing.png")
        let headers: [(String, CGImage?, HeaderArt)] = [
            ("header-gate-healthy", gate, HeaderArt(bytesPerSecond: 0)),
            ("header-gate-busy-fjord", gate, HeaderArt(tint: .fjord, bytesPerSecond: 90_000_000)),
            ("header-gate-dusk", gate, HeaderArt(tint: .dusk)),
            ("header-gate-tide", gate, HeaderArt(tint: .tide)),
            ("header-gate-glacier", gate, HeaderArt(tint: .glacier)),
            ("header-gate-warning", gate, HeaderArt(state: .warning)),
            ("header-gate-error", gate, HeaderArt(state: .error)),
            ("header-gate-offline", gate, HeaderArt(state: .offline)),
            ("header-home", crossing, HeaderArt(plate: .theCrossing, bytesPerSecond: 20_000_000)),
            ("header-drawn", nil, HeaderArt()),
            ("header-drawn-offline", nil, HeaderArt(state: .offline)),
        ]
        for (name, image, art) in headers where wants(name) {
            let renderer = header(image, art, seconds: 30)
            try still(name, size: headerSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
        }
        if options.measure { try measureHeader(gate) }
        if options.movies { try await movies(gate) }
    }

    func wants(_ name: String) -> Bool { options.only.map { name.contains($0) } ?? !options.measure }
    var realmSize: (Int, Int) { pixels(options.width, options.height) }
    var headerSize: (Int, Int) { pixels(options.width - 240, 300) }
    func pixels(_ w: Int, _ h: Int) -> (Int, Int) { (Int(Double(w) * options.scale) & ~1, Int(Double(h) * options.scale) & ~1) }

    func realm(_ scene: FlowScene, seconds: Double) -> FlowRenderer {
        let renderer = FlowRenderer(gpu: gpu)
        renderer.show(scene)
        for _ in 0..<Int(seconds * 60) { renderer.step(1 / 60) }
        return renderer
    }

    func header(_ image: CGImage?, _ art: HeaderArt, seconds: Double) -> HeaderArtRenderer {
        let renderer = HeaderArtRenderer(gpu: gpu)
        renderer.setPlate(image)
        renderer.show(art)
        for _ in 0..<Int(seconds * 30) { renderer.step(1 / 30) }
        return renderer
    }

    func plate(_ name: String) throws -> CGImage? {
        guard let folder = options.plates else { return nil }
        guard let source = CGImageSourceCreateWithURL(folder.appending(path: name) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Problem("can't read \(name) in \(folder.path)") }
        return image
    }

    // MARK: Pictures

    @discardableResult
    func render(_ texture: any MTLTexture, _ draw: Draw) throws -> (gpu: Double, cpu: Double) {
        guard let commands = gpu.queue.makeCommandBuffer() else { throw Problem("no command buffer") }
        let start = CACurrentMediaTime()
        draw(texture, commands)
        commands.commit()
        let encoded = CACurrentMediaTime() - start
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
        return (commands.gpuEndTime - commands.gpuStartTime, encoded)
    }

    func still(_ name: String, size: (Int, Int), _ draw: Draw) throws {
        guard let texture = gpu.readableTarget(width: size.0, height: size.1) else { throw Problem("no texture") }
        try render(texture, draw)
        let row = size.0 * 4
        var bytes = [UInt8](repeating: 0, count: row * size.1)
        texture.getBytes(&bytes, bytesPerRow: row, from: MTLRegionMake2D(0, 0, size.0, size.1), mipmapLevel: 0)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let url = options.folder.appending(path: "\(name).png")
        guard let context = CGContext(data: &bytes, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: row,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info), let image = context.makeImage(),
              let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw Problem("can't write \(name).png") }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw Problem("can't write \(name).png") }
        print("\(url.path)  \(size.0)x\(size.1)")
    }

    // MARK: Movies

    func movies(_ gate: CGImage?) async throws {
        // Calm, then transfers start, then one stalls and a server goes away: every change the realm can show.
        let renderer = realm(.previewCalm, seconds: 12)
        try await movie("realm", size: realmSize, seconds: 8) { frame, texture, commands in
            if frame == 60 { renderer.show(.previewBusy) }
            if frame == 330 { renderer.show(.previewTrouble) }
            renderer.step(1 / 60)
            renderer.draw(into: texture, scale: options.scale, commands: commands)
        }
        let art = header(gate, HeaderArt(tint: .cyan), seconds: 20)
        try await movie("header", size: headerSize, seconds: 8) { frame, texture, commands in
            if frame == 120 { art.show(HeaderArt(bytesPerSecond: 90_000_000)) }
            if frame == 270 { art.show(HeaderArt(state: .offline)) }
            if frame == 390 { art.show(HeaderArt()) }
            art.step(1 / 60)
            art.draw(into: texture, scale: options.scale, commands: commands)
        }
    }

    func movie(_ name: String, size: (Int, Int), seconds: Int,
               _ draw: @MainActor (Int, any MTLTexture, any MTLCommandBuffer) -> Void) async throws {
        let url = options.folder.appending(path: "\(name).mp4")
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.0, AVVideoHeightKey: size.1,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: size.0 * size.1 * 6, AVVideoExpectedSourceFrameRateKey: 60],
        ])
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA), size: CVImageSize(width: size.0, height: size.1)))
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        guard let texture = gpu.readableTarget(width: size.0, height: size.1), let pool = receiver.pixelBufferPool else { throw Problem("no texture") }
        for frame in 0..<seconds * 60 {
            try render(texture) { draw(frame, $0, $1) }
            let pixels = try pool.makeMutablePixelBuffer()
            pixels.withUnsafeBuffer { buffer in
                CVPixelBufferLockBaseAddress(buffer, [])
                texture.getBytes(CVPixelBufferGetBaseAddress(buffer)!, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                 from: MTLRegionMake2D(0, 0, size.0, size.1), mipmapLevel: 0)
                CVPixelBufferUnlockBaseAddress(buffer, [])
            }
            try await receiver.append(CVReadOnlyPixelBuffer(pixels), with: CMTime(value: CMTimeValue(frame), timescale: 60))
        }
        receiver.finish()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        print("\(url.path)  \(size.0)x\(size.1), \(seconds) s")
    }

    // MARK: Frame times

    func measureRealm(_ name: String, _ scene: FlowScene) throws {
        for scale in [1.0, 2.0] {
            for bloom in [true, false] {
                let renderer = realm(scene, seconds: 3)
                renderer.hasBloom = bloom
                let w = Int(Double(options.width) * scale), h = Int(Double(options.height) * scale)
                try measure("realm \(name)\(bloom ? "" : ", no bloom") \(w)x\(h)", w, h) {
                    renderer.step(1 / 60)
                    renderer.draw(into: $0, scale: scale, commands: $1)
                }
            }
        }
    }

    func measureHeader(_ gate: CGImage?) throws {
        let renderer = header(gate, HeaderArt(bytesPerSecond: 90_000_000), seconds: 1), (w, h) = headerSize
        try measure("header \(w)x\(h)", w, h) {
            renderer.step(1 / 30)
            renderer.draw(into: $0, scale: options.scale, commands: $1)
        }
    }

    func measure(_ name: String, _ width: Int, _ height: Int, _ draw: Draw) throws {
        guard let texture = gpu.target(width: width, height: height) else { throw Problem("no texture") }
        for _ in 0..<60 { try render(texture, draw) }
        let times = try (0..<600).map { _ in try render(texture, draw) }
        func line(_ values: [Double]) -> String {
            let sorted = values.sorted().map { $0 * 1000 }
            return String(format: "median %.2f ms, 95%% %.2f ms, worst %.2f ms", sorted[300], sorted[570], sorted[599])
        }
        print("\(name): GPU \(line(times.map(\.gpu))); CPU \(line(times.map(\.cpu)))")
    }
}

do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    let start = CACurrentMediaTime()
    let gpu = try FlowGPU()
    print(String(format: "%@: shaders and noise ready in %.0f ms", gpu.device.name, (CACurrentMediaTime() - start) * 1000))
    try await Tool(options: options, gpu: gpu).run()
} catch {
    FileHandle.standardError.write(Data("vhflow-render: \(error)\n".utf8))
    exit(1)
}
