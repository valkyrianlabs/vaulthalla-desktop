import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import VHFlow

// Renders VHFlow's preview scenes offscreen: no window, no app.
//
//   vhflow-render <folder> [--only name] [--size 1440x900] [--scale 2] [--plates folder] [--corner 420x260] [--movies] [--measure] [--check]
//
// --corner: the upper left part, in points, that the realm leaves free (``FlowView``'s `corner`).
// --check: text contrast on every header, and the range of the brighter-than-white output.

struct Options {
    var folder = URL(filePath: ".")
    var only: String?
    var width = 1440, height = 900
    var scale = 2.0
    var corner = SIMD2<Double>.zero
    var plates: URL?
    var movies = false, measure = false, check = false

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
            case "--corner":
                let parts = try value(a).split(separator: "x").compactMap { Double($0) }
                guard parts.count == 2 else { throw Problem("--corner is WIDTHxHEIGHT in points") }
                corner = SIMD2(parts[0], parts[1])
            case "--scale":
                guard let s = Double(try value(a)), s > 0 else { throw Problem("--scale is a number above 0") }
                scale = s
            case "--plates": plates = URL(filePath: try value(a))
            case "--movies": movies = true
            case "--measure": measure = true
            case "--check": check = true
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
        // The same realm narrower: second lines go, then quiet vaults fold into their servers.
        for (name, width, height, scene) in [("realm-900", 900, 640, FlowScene.previewBusy), ("realm-640", 640, 560, .previewBusy), ("realm-640-trouble", 640, 560, .previewTrouble)] where wants(name) {
            let renderer = realm(scene, seconds: 21, size: (width, height))
            try still(name, size: pixels(width, height)) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
        }
        try interactions()
        try events()
        for (name, look) in [("realm-increase-contrast", FlowLook(increasesContrast: true)), ("realm-reduce-transparency", FlowLook(reducesTransparency: true))] where wants(name) {
            let renderer = realm(.previewBusy, seconds: 21)
            renderer.look = look
            for _ in 0..<60 { renderer.step(1 / 60) }
            try still(name, size: realmSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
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
            ("header-gate-cyan-busy", gate, HeaderArt(bytesPerSecond: 90_000_000)),
            ("header-home", crossing, HeaderArt(plate: .theCrossing, bytesPerSecond: 20_000_000)),
            ("header-drawn", nil, HeaderArt()),
            ("header-drawn-offline", nil, HeaderArt(state: .offline)),
        ]
        for (name, image, art) in headers where wants(name) {
            let renderer = header(image, art, seconds: 30)
            try still(name, size: headerSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
        }
        // A server that comes back: the light goes round the ring once.
        for frame in [0, 9, 18, 27, 36] where wants("header-gate-return") {
            var art = HeaderArt(state: .offline)
            let renderer = header(gate, art, seconds: 5)
            (art.state, art.returns) = (.healthy, 1)
            renderer.show(art)
            for _ in 0..<frame { renderer.step(1 / 60) }
            try still("header-gate-return-\(frame)", size: headerSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
        }
        if options.measure { try measurePlacing(); try measureZoomed(); try measureHeader(gate) }
        if options.check { try check(headers) }
        if options.movies { try await movies(gate) }
    }

    func wants(_ name: String) -> Bool { options.only.map { name.contains($0) } ?? !(options.measure || options.check) }
    var realmSize: (Int, Int) { pixels(options.width, options.height) }
    var headerSize: (Int, Int) { pixels(options.width - 240, 300) }
    func pixels(_ w: Int, _ h: Int) -> (Int, Int) { (Int(Double(w) * options.scale) & ~1, Int(Double(h) * options.scale) & ~1) }

    func realm(_ scene: FlowScene, seconds: Double, size: (Int, Int)? = nil) -> FlowRenderer {
        let renderer = FlowRenderer(gpu: gpu)
        renderer.corner = options.corner
        renderer.resize(width: Double(size?.0 ?? options.width), height: Double(size?.1 ?? options.height))
        renderer.show(scene)
        for _ in 0..<Int(seconds * 60) { renderer.step(1 / 60) }
        return renderer
    }

    /// Pointing, selecting, and the camera with one server.
    func interactions() throws {
        let scenes: [(String, FlowScene, @MainActor (FlowRenderer) -> Void)] = [
            ("realm-hover", .previewBusy, { $0.hover("at-backups") }),
            ("realm-pointer", .previewBusy, { $0.point(at: SIMD2(0.30, 0.62)) }),
            ("realm-select-vault", .previewBusy, { $0.select("ns-archive") }),
            ("realm-select-server", .previewTrouble, { $0.select("studio") }),
            ("realm-zoom", .previewBusy, { _ = $0.zoom(by: 2, at: SIMD2(0.36, 0.30)) }),
            ("focus-northstar", .previewBusy, { $0.focus(on: "northstar") }),
            ("focus-studio-trouble", .previewTrouble, { $0.focus(on: "studio") }),
            ("focus-mac", .previewBusy, { $0.focus(on: "mac") }),
        ]
        for (name, scene, act) in scenes where wants(name) {
            let renderer = realm(scene, seconds: 21)
            act(renderer)
            // The first draw places the words, the rest lets them and the camera arrive.
            try still(name, size: realmSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
            for _ in 0..<120 { renderer.step(1 / 60) }
            try still(name, size: realmSize) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
        }
        if wants("focus-flight") {
            let renderer = realm(.previewBusy, seconds: 21)
            guard let texture = gpu.readableTarget(width: realmSize.0, height: realmSize.1) else { throw Problem("no texture") }
            try render(texture) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
            renderer.focus(on: "northstar")
            for frame in 1...30 {
                renderer.step(1 / 60)
                let draw: Draw = { renderer.draw(into: $0, scale: options.scale, commands: $1) }
                if frame % 10 == 0 { try still("focus-flight-\(frame * 1000 / 60)ms", size: realmSize, draw) } else { try render(texture, draw) }
            }
        }
    }

    /// What just happened, at three moments, and as a picture that holds still shows it.
    func events() throws {
        for (name, before, after, events) in FlowScene.previewEvents where wants("event-\(name)") {
            let renderer = realm(before, seconds: 21)
            let draw: Draw = { renderer.draw(into: $0, scale: options.scale, commands: $1) }
            renderer.show(after)
            renderer.play(events)
            for frame in 1...150 {
                renderer.step(1 / 60)
                if [24, 48, 84, 114].contains(frame) { try still("event-\(name)-\(frame * 1000 / 60)ms", size: realmSize, draw) }
            }
            let resting = realm(before, seconds: 1)
            resting.show(after)
            resting.play(events)
            resting.settle()
            try still("event-\(name)-reduce-motion", size: realmSize) { resting.draw(into: $0, scale: options.scale, commands: $1) }
        }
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
        try await stories()
        guard options.only == nil else { return }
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
            if frame == 390 {
                var back = HeaderArt()
                back.returns = 1
                art.show(back)
            }
            art.step(1 / 60)
            art.draw(into: texture, scale: options.scale, commands: commands)
        }
    }

    /// A scene that changes at given frames, from a realm at rest (or from nothing).
    func story(_ name: String, from scene: FlowScene?, seconds: Int, _ acts: [Int: @MainActor (FlowRenderer) -> Void]) async throws {
        guard options.only.map({ name.contains($0) }) ?? true else { return }
        let renderer = scene.map { realm($0, seconds: 12) } ?? FlowRenderer(gpu: gpu)
        try await movie(name, size: realmSize, seconds: seconds) { frame, texture, commands in
            acts[frame]?(renderer)
            renderer.step(1 / 60)
            renderer.draw(into: texture, scale: options.scale, commands: commands)
        }
    }

    func stories() async throws {
        var without = FlowScene.previewBusy
        without.nodes.removeAll { $0.id == "studio" || $0.home == "studio" || $0.id == "r2-design" }
        without.links.removeAll { l in !without.nodes.contains { $0.id == l.from } || !without.nodes.contains { $0.id == l.to } }
        var fewer = FlowScene.previewCalm
        fewer.nodes.removeAll { $0.id == "ns-photos" || $0.id == "aws-photos" }
        fewer.links.removeAll { $0.from == "ns-photos" }
        try await story("opening", from: nil, seconds: 4, [0: { $0.show(.previewBusy) }])
        try await story("arrival", from: without, seconds: 4, [40: { $0.show(.previewBusy) }])
        try await story("departure", from: .previewCalm, seconds: 4, [40: { $0.show(fewer) }, 150: { $0.show(.previewCalm) }])
        try await story("reconnect", from: .previewTrouble, seconds: 4, [50: { $0.show(.previewBusy) }])
        try await story("hover-select", from: .previewBusy, seconds: 7, [
            40: { $0.hover("at-backups") }, 120: { $0.hover("ns-archive") }, 170: { $0.select("ns-archive") },
            260: { $0.hover(nil); $0.select("atlas") }, 350: { $0.select(nil) },
        ])
        var acts: [Int: @MainActor (FlowRenderer) -> Void] = [:]
        for (i, one) in FlowScene.previewEvents.enumerated() {
            acts[30 + i * 240] = { $0.show(one.before) }
            acts[90 + i * 240] = { $0.show(one.after); $0.play(one.events) }
        }
        try await story("events", from: .previewCalm, seconds: 4 * FlowScene.previewEvents.count + 1, acts)
        try await story("pointer", from: .previewBusy, seconds: 6, Dictionary(uniqueKeysWithValues: (0..<330).map { frame in
            let t = Double(frame) / 330 * 2 * .pi
            return (frame, { $0.point(at: SIMD2(0.5 + 0.34 * sin(t), 0.5 + 0.28 * cos(t * 1.5))) })
        }))
        try await story("focus", from: .previewBusy, seconds: 7, [40: { $0.focus(on: "northstar") }, 190: { $0.focus(on: "studio") }, 310: { $0.focus(on: nil) }])
    }

    // MARK: Checks

    /// The least contrast text has on each header, and what the bright output holds. Fails when one is out of bounds.
    func check(_ headers: [(String, CGImage?, HeaderArt)]) throws {
        let (w, h) = headerSize
        var worst = Double.infinity
        guard let texture = gpu.readableTarget(width: w, height: h) else { throw Problem("no texture") }
        for (name, image, art) in headers {
            let renderer = header(image, art, seconds: 0)
            var least = (muted: Double.infinity, faint: Double.infinity)
            for _ in 0..<8 {
                for _ in 0..<150 { renderer.step(1 / 30) }
                try render(texture) { renderer.draw(into: $0, scale: options.scale, commands: $1) }
                let c = leastContrast(texture, art.words)
                least = (min(least.muted, c.muted), min(least.faint, c.faint))
            }
            worst = min(worst, least.faint)
            print(String(format: "%@: muted text %.2f:1, faint text %.2f:1 at the brightest pixel under words", name, least.muted, least.faint))
        }
        guard let bright = gpu.readableTarget(width: realmSize.0, height: realmSize.1, bright: true) else { throw Problem("no texture") }
        for headroom in [1.0, 2, 16] {
            let renderer = realm(.previewBusy, seconds: 21)
            try render(bright) { renderer.draw(into: $0, scale: options.scale, headroom: headroom, commands: $1) }
            var values = [Float16](repeating: 0, count: realmSize.0 * realmSize.1 * 4)
            values.withUnsafeMutableBytes {
                bright.getBytes($0.baseAddress!, bytesPerRow: realmSize.0 * 8, from: MTLRegionMake2D(0, 0, realmSize.0, realmSize.1), mipmapLevel: 0)
            }
            let top = values.max() ?? 0, low = values.min() ?? 0, finite = values.allSatisfy(\.isFinite)
            let above = stride(from: 0, to: values.count, by: 4).filter { max(values[$0], values[$0 + 1], values[$0 + 2]) > 1.003 }.count
            // Encoded with the sRGB curve: 3 times white is 1.63 there.
            let limit = 1.055 * pow(min(headroom, 3), 1 / 2.4) - 0.055 + 0.003
            print(String(format: "bright output, headroom %.0f: %.3f to %.3f (limit %.3f), %.2f%% of pixels above white, all finite: %@", headroom, Double(low),
                         Double(top), limit, Double(above) / Double(values.count / 4) * 100, finite ? "yes" : "no"))
            guard finite, Double(top) <= limit, Double(low) >= -0.003, headroom > 1 || above == 0 else { throw Problem("the bright output is out of range") }
        }
        guard worst >= 4.5 else { throw Problem("text on a header is below 4.5:1") }
    }

    func leastContrast(_ texture: any MTLTexture, _ words: CGRect) -> (muted: Double, faint: Double) {
        let w = texture.width, h = texture.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let linear = (0..<256).map { v -> Double in let s = Double(v) / 255; return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
        func light(_ r: Int, _ g: Int, _ b: Int) -> Double { 0.2126 * linear[r] + 0.7152 * linear[g] + 0.0722 * linear[b] }
        var most = 0.0
        for y in Int(words.minY * Double(h))..<min(Int(words.maxY * Double(h)), h) {
            for x in Int(words.minX * Double(w))..<min(Int(words.maxX * Double(w)), w) {
                let i = (y * w + x) * 4
                most = max(most, light(Int(bytes[i + 2]), Int(bytes[i + 1]), Int(bytes[i])))
            }
        }
        func contrast(_ text: Double) -> Double { (text + 0.05) / (most + 0.05) }
        return (contrast(light(0xB4, 0xC4, 0xD3)), contrast(light(0x91, 0xA6, 0xBA)))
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
            for (without, bloom, mirror) in [("", true, true), (", no reflection", true, false), (", no bloom", false, true)] {
                let renderer = realm(scene, seconds: 3)
                renderer.hasBloom = bloom
                renderer.hasMirror = mirror
                let w = Int(Double(options.width) * scale), h = Int(Double(options.height) * scale)
                try measure("realm \(name)\(without) \(w)x\(h)", w, h) {
                    renderer.step(1 / 60)
                    renderer.draw(into: $0, scale: scale, commands: $1)
                }
            }
        }
    }

    /// The dearest frames: a new selection every frame, so words are placed anew each time.
    func measurePlacing() throws {
        let renderer = realm(.previewBusy, seconds: 3), (w, h) = realmSize
        var turn = 0
        try measure("realm busy, words placed every frame \(w)x\(h)", w, h) {
            turn += 1
            renderer.select(turn % 2 == 0 ? "ns-archive" : "atlas")
            renderer.step(1 / 60)
            renderer.draw(into: $0, scale: options.scale, commands: $1)
        }
    }

    /// Close up, where strands and glows cover the most pixels.
    func measureZoomed() throws {
        let renderer = realm(.previewBusy, seconds: 3), (w, h) = realmSize
        while renderer.zoom(by: 1.3, at: SIMD2(0.45, 0.35)) {}
        for _ in 0..<120 { renderer.step(1 / 60) }
        try measure("realm busy, zoomed all the way in \(w)x\(h)", w, h) {
            renderer.step(1 / 60)
            renderer.draw(into: $0, scale: options.scale, commands: $1)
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
    print(String(format: "%@: shaders (%@) and noise ready in %.0f ms", gpu.device.name, gpu.shadersAreBuilt ? "built ahead" : "compiled now, no \(FlowGPU.shaderLibraryName)", (CACurrentMediaTime() - start) * 1000))
    try await Tool(options: options, gpu: gpu).run()
} catch {
    FileHandle.standardError.write(Data("vhflow-render: \(error)\n".utf8))
    exit(1)
}
