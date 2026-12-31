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
}
