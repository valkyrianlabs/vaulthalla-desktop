import Foundation
import simd

/// The design tokens the renderer draws with (sRGB, converted to linear light for the GPU). The same values as the app's
/// theme and the web console; nothing here is a colour of its own.
enum FlowPalette {
    static let canvas = hex(0x060B11)
    static let panel = hex(0x0C141E)
    static let cyan = hex(0x22D3EE)
    static let cyanLight = hex(0x67E8F9)
    static let healthy = hex(0x5DE2B2)
    static let warning = hex(0xFFC475)
    static let error = hex(0xFF9088)
    static let text = hex(0xECF3FA)
    static let textMuted = hex(0xB4C4D3)
    static let textFaint = hex(0x91A6BA)

    static func color(_ state: FlowNode.State) -> SIMD3<Float> {
        switch state {
        case .healthy: cyan
        case .idle: mix(cyan, textFaint, t: 0.55)
        case .warning: warning
        case .error: error
        case .offline, .unknown: textFaint
        }
    }

    /// Never a status colour: what moves is told apart by its particles' shape first.
    static func color(_ activity: FlowLink.Activity) -> SIMD3<Float> {
        switch activity {
        case .uploading: cyan
        case .downloading: cyanLight
        case .syncing: mix(cyan, cyanLight, t: 0.5)
        case .mirroring: text
        }
    }

    static func hex(_ value: UInt32) -> SIMD3<Float> {
        let srgb = SIMD3<Float>(Float((value >> 16) & 0xFF), Float((value >> 8) & 0xFF), Float(value & 0xFF)) / 255
        return SIMD3(linear(srgb.x), linear(srgb.y), linear(srgb.z))
    }

    static func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

    // MARK: Derived colours

    /// Relative luminance (WCAG) of a colour in linear light.
    static func luminance(_ c: SIMD3<Float>) -> Double { 0.2126 * Double(c.x) + 0.7152 * Double(c.y) + 0.0722 * Double(c.z) }

    /// Linear sRGB to OKLab (Ottosson).
    static func oklab(_ c: SIMD3<Float>) -> SIMD3<Double> {
        let c = SIMD3<Double>(c)
        let l = cbrt(0.4122214708 * c.x + 0.5363325363 * c.y + 0.0514459929 * c.z)
        let m = cbrt(0.2119034982 * c.x + 0.6806995451 * c.y + 0.1073969566 * c.z)
        let s = cbrt(0.0883024619 * c.x + 0.2817188376 * c.y + 0.6299787005 * c.z)
        return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    static func fromOKLab(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let l = pow(c.x + 0.3963377774 * c.y + 0.2158037573 * c.z, 3)
        let m = pow(c.x - 0.1055613458 * c.y - 0.0638541728 * c.z, 3)
        let s = pow(c.x - 0.0894841775 * c.y - 1.2914855480 * c.z, 3)
        return SIMD3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                     -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                     -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }

    /// The colour with its hue turned and as colourful as before. Where sRGB can't show that so bright, it is a little darker.
    static func turned(_ color: SIMD3<Float>, degrees: Double) -> SIMD3<Float> {
        let lab = oklab(color), chroma = hypot(lab.y, lab.z), hue = atan2(lab.z, lab.y) + degrees * .pi / 180
        for part in stride(from: 1.0, through: 0, by: -0.005) {
            let c = fromOKLab(SIMD3(lab.x * part, cos(hue) * chroma, sin(hue) * chroma))
            if c.min() >= -1e-4, c.max() <= 1.0001 { return SIMD3<Float>(simd_clamp(c, .zero, .one)) }
        }
        return color
    }
}
