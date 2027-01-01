import AppKit
import CoreText
import Metal
import simd

/// The names and figures, set once with Core Text into one texture and drawn in the same pass as the nodes: text that
/// follows the camera without laying out a view per name every frame. Redrawn only when a word or the scale changes.
@MainActor
final class FlowLabels {
    enum Style: Hashable {
        case title, name, detail, note

        var font: NSFont {
            switch self {
            case .title: .systemFont(ofSize: 15, weight: .semibold)
            case .name: .systemFont(ofSize: 12.5, weight: .medium)
            case .detail: .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            case .note: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            }
        }
    }

    struct Key: Hashable { var text: String, style: Style }
    struct Entry { var uv: SIMD4<Float>, size: SIMD2<Float> }

    private(set) var texture: (any MTLTexture)?
    private(set) var entries: [Key: Entry] = [:]
    private var scale: CGFloat = 0
    /// Empty room round each piece of text, in points: its shade needs it.
    static let margin: CGFloat = 9
    static let widest: CGFloat = 170

    /// Without a GPU the words are only measured (tests place them without one).
    func prepare(_ keys: Set<Key>, scale: CGFloat, gpu: FlowGPU?, commands: (any MTLCommandBuffer)?) {
        guard scale != self.scale || !keys.isSubset(of: entries.keys) || entries.count > keys.count + 200 else { return }
        self.scale = scale
        let lines = keys.sorted { ($0.text, "\($0.style)") < ($1.text, "\($1.style)") }.map { key -> (Key, CTLine, CGSize, CGFloat) in
            let attributes: [NSAttributedString.Key: Any] = [.font: key.style.font, .foregroundColor: NSColor.white]
            var line = CTLineCreateWithAttributedString(NSAttributedString(string: key.text, attributes: attributes))
            let end = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            line = CTLineCreateTruncatedLine(line, Double(Self.widest), .middle, end) ?? line
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return (key, line, CGSize(width: ceil(width) + 2 * Self.margin, height: ceil(ascent + descent) + 2 * Self.margin), descent)
        }
        // Shelves in a sheet of fixed width.
        let width = Int(1024 * scale)
        var at = CGPoint.zero, shelf: CGFloat = 0, places: [CGPoint] = []
        for (_, _, size, _) in lines {
            if at.x + size.width > 1024 { at = CGPoint(x: 0, y: at.y + shelf); shelf = 0 }
            places.append(at)
            at.x += size.width
            shelf = max(shelf, size.height)
        }
        let height = Int(((at.y + shelf) * scale / 64).rounded(.up)) * 64
        entries = [:]
        guard height > 0, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { texture = nil; return }
        context.scaleBy(x: scale, y: scale)
        context.setAllowsFontSmoothing(false)
        let tall = CGFloat(height) / scale
        for ((key, line, size, descent), place) in zip(lines, places) {
            context.textPosition = CGPoint(x: place.x + Self.margin, y: tall - place.y - size.height + Self.margin + descent)
            CTLineDraw(line, context)
            entries[key] = Entry(
                uv: SIMD4(Float(place.x / 1024), Float(place.y / tall), Float((place.x + size.width) / 1024), Float((place.y + size.height) / tall)),
                size: SIMD2(Float(size.width * scale), Float(size.height * scale)))
        }
        guard let gpu, let commands else { return }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: true)
        d.usage = .shaderRead
        d.storageMode = .shared
        texture = gpu.device.makeTexture(descriptor: d)
        guard let texture, let data = context.data else { return }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: context.bytesPerRow)
        if let blit = commands.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
        }
    }
}
