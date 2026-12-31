import SwiftUI

/// Vaulthalla's design tokens, the same as the web console's (`web/src/app/globals.css`): change both together. Dark only: the near-black
/// canvas with one cyan accent is the product's identity. Status colors live on `StatusTone`, because only the
/// backend decides which one applies.
enum Theme {
    /// Controls, small chips.
    static let radiusControl: CGFloat = 8
    /// Cards and tiles (`--radius-card`).
    static let radiusCard: CGFloat = 14
    /// Large panels (`--radius-panel`).
    static let radiusPanel: CGFloat = 20

    /// Detail pages use one gutter so panels line up across sections.
    static let pagePadding: CGFloat = 28
    static let stackSpacing: CGFloat = 16
    /// The longest a line of prose gets (about 90 characters): pages use the whole window, sentences don't.
    static let proseWidth: CGFloat = 720
}

extension Color {
    nonisolated fileprivate init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }

    // Canvas
    static let canvas = Color(hex: 0x060B11)
    /// Panels, solid enough to read a dense table on.
    static let canvasRaised = Color(hex: 0x0C141E)
    /// The sidebar.
    static let rail = Color(hex: 0x0B121B)
    /// The selected row.
    static let selection = Color(hex: 0x11323E)

    // Surfaces: translucent steps, so they stack on the canvas and on a panel.
    static let surface1 = Color(hex: 0xB4C4D3, opacity: 0.035)
    static let surface2 = Color(hex: 0xB4C4D3, opacity: 0.065)
    static let surface3 = Color(hex: 0xB4C4D3, opacity: 0.11)
    static let surfaceSolid = Color(hex: 0x0C141E)

    // Lines
    static let line = Color(hex: 0x20303E)
    static let lineStrong = Color(hex: 0x34495C)

    // Foreground: solid tones, so contrast doesn't depend on what is behind.
    static let fg = Color(hex: 0xECF3FA)
    static let fgMuted = Color(hex: 0xB4C4D3)
    static let fgSubtle = Color(hex: 0x91A6BA)
    /// Placeholders, disabled text and decoration. Still 4.5:1 on a panel.
    static let fgFaint = Color(hex: 0x7A8FA3)

    // The one brand cyan. Text uses `accentText` (higher contrast); fills use `accentFill` with `accentInk` on top.
    static let accentFill = Color(hex: 0x22D3EE)
    static let accentText = Color(hex: 0x67E8F9)
    static let accentInk = Color(hex: 0x031318)
    static let accentSoft = Color(hex: 0x22D3EE, opacity: 0.12)
    static let accentLine = Color(hex: 0x22D3EE, opacity: 0.36)
    static let accentGlow = Color(hex: 0x22D3EE, opacity: 0.35)

    // Status: read these through `StatusTone`, which also says the symbol.
    nonisolated static let statusOk = Color(hex: 0x5DE2B2)
    nonisolated static let statusInfo = Color(hex: 0x38BDF8)
    nonisolated static let statusWarn = Color(hex: 0xFFC475)
    nonisolated static let statusDanger = Color(hex: 0xFF9088)
    nonisolated static let statusUnknown = Color(hex: 0x94A3B8)

    /// Chart series, in this order. Never status colours; neighbours stay apart for colour-blind readers.
    static let series = [Color(hex: 0x22D3EE), Color(hex: 0x8B7CF6), Color(hex: 0xD857B0)]
    /// The part of a whole that isn't the subject (misses, everything else).
    static let seriesRest = Color(hex: 0x7A8FA3, opacity: 0.6)
}

extension ShapeStyle where Self == Color {
    static var canvas: Color { .canvas }
    static var canvasRaised: Color { .canvasRaised }
    static var rail: Color { .rail }
    static var selection: Color { .selection }
    static var surface1: Color { .surface1 }
    static var surface2: Color { .surface2 }
    static var surface3: Color { .surface3 }
    static var surfaceSolid: Color { .surfaceSolid }
    static var line: Color { .line }
    static var lineStrong: Color { .lineStrong }
    static var fg: Color { .fg }
    static var fgMuted: Color { .fgMuted }
    static var fgSubtle: Color { .fgSubtle }
    static var fgFaint: Color { .fgFaint }
    static var accentFill: Color { .accentFill }
    static var accentText: Color { .accentText }
    static var accentInk: Color { .accentInk }
    static var accentSoft: Color { .accentSoft }
    static var accentLine: Color { .accentLine }
}

/// The detail canvas: near-black with the web's faint cyan bloom from the top left.
struct CanvasBackground: View {
    var body: some View {
        ZStack {
            Color.canvas
            RadialGradient(
                colors: [Color(hex: 0x22D3EE, opacity: 0.075), .clear],
                center: UnitPoint(x: 0.12, y: -0.12),
                startRadius: 0,
                endRadius: 760
            )
            RadialGradient(
                colors: [Color(hex: 0x38BDF8, opacity: 0.04), .clear],
                center: UnitPoint(x: 1, y: -0.08),
                startRadius: 0,
                endRadius: 620
            )
        }
        .ignoresSafeArea()
    }
}

extension View {
    /// Places a page on the Vaulthalla canvas. Text that names no role is body text.
    func vaulthallaCanvas() -> some View {
        font(.bodyText).background { CanvasBackground() }
    }
}
