import AppKit
import VHNodes

/// The menu bar item's image (design/mac-experience.md §2): the Vaulthalla mark, with the fleet's state told by shape
/// and never by colour. A template image, so macOS draws it for a light or dark menu bar, a tinted one, and for
/// people who cannot tell red from green.
///
/// The app icon's illustration can't be read at this size, so the mark is a shield with a V: the vault, and the name.
/// The fleet's state sits at the top right, a running sync at the bottom right: an arrow while files are on their way, an
/// exclamation mark when one failed or nothing moves any more.
nonisolated enum MenuBarIcon {
    static let size = NSSize(width: 18, height: 18)

    private struct Shown: Hashable {
        var level: FleetStatus.Level
        var sync: SyncSign?
    }
    @MainActor private static var cache: [Shown: NSImage] = [:]

    @MainActor static func image(for level: FleetStatus.Level, sync: SyncSign? = nil) -> NSImage {
        let shown = Shown(level: level, sync: sync)
        if let cached = cache[shown] { return cached }
        let image = NSImage(size: size, flipped: false) { _ in
            draw(level)
            if let sync { draw(sync) }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description(of: level) + (sync.map { ". \($0.text)" } ?? "")
        cache[shown] = image
        return image
    }

    static func description(of level: FleetStatus.Level) -> String {
        switch level {
        case .notReporting: "Vaulthalla, not reporting"
        case .quiet: "Vaulthalla, all quiet"
        case .warnings: "Vaulthalla, warnings"
        case .attention: "Vaulthalla, needs attention"
        }
    }

    /// Draws in an 18-point box, origin bottom left. Template images use only alpha: black is "ink".
    private static func draw(_ level: FleetStatus.Level) {
        let ink = NSColor.black.withAlphaComponent(level == .notReporting ? 0.45 : 1)
        ink.setStroke()
        ink.setFill()

        // The shield: flat top, straight sides, a pointed base.
        let shield = NSBezierPath()
        shield.move(to: NSPoint(x: 3.25, y: 15.25))
        shield.line(to: NSPoint(x: 14.75, y: 15.25))
        shield.line(to: NSPoint(x: 14.75, y: 8.6))
        shield.curve(to: NSPoint(x: 9, y: 1.9), controlPoint1: NSPoint(x: 14.75, y: 5.4),
                     controlPoint2: NSPoint(x: 12.3, y: 3.1))
        shield.curve(to: NSPoint(x: 3.25, y: 8.6), controlPoint1: NSPoint(x: 5.7, y: 3.1),
                     controlPoint2: NSPoint(x: 3.25, y: 5.4))
        shield.close()
        shield.lineWidth = 1.5
        shield.lineJoinStyle = .round
        shield.stroke()

        // The V.
        let letter = NSBezierPath()
        letter.move(to: NSPoint(x: 6.2, y: 12))
        letter.line(to: NSPoint(x: 9, y: 6.1))
        letter.line(to: NSPoint(x: 11.8, y: 12))
        letter.lineWidth = 1.7
        letter.lineCapStyle = .round
        letter.lineJoinStyle = .round
        letter.stroke()

        // The badge, top right: filled for "needs attention", hollow for "warnings only". A gap is cut around it
        // first so it reads against the shield.
        guard level == .attention || level == .warnings else { return }
        let center = NSPoint(x: 14.1, y: 14.1)
        cut(NSRect(x: center.x - 4.9, y: center.y - 4.9, width: 9.8, height: 9.8))
        if level == .attention {
            NSBezierPath(ovalIn: NSRect(x: center.x - 3.6, y: center.y - 3.6, width: 7.2, height: 7.2)).fill()
        } else {
            let ring = NSBezierPath(ovalIn: NSRect(x: center.x - 2.9, y: center.y - 2.9, width: 5.8, height: 5.8))
            ring.lineWidth = 1.5
            ring.stroke()
        }
    }

    /// The sync sign, bottom right, where the shield's side runs in to its point.
    private static func draw(_ sign: SyncSign) {
        NSColor.black.setStroke()
        NSColor.black.setFill()
        let x = 14.4
        cut(NSRect(x: x - 4.4, y: -1.8, width: 8.8, height: 11.8))
        switch sign {
        case .moving:
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: x, y: 0.9))
            arrow.line(to: NSPoint(x: x, y: 7))
            arrow.move(to: NSPoint(x: x - 2.6, y: 4.6))
            arrow.line(to: NSPoint(x: x, y: 7.2))
            arrow.line(to: NSPoint(x: x + 2.6, y: 4.6))
            arrow.lineWidth = 1.6
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            arrow.stroke()
        case .trouble:
            let stem = NSBezierPath()
            stem.move(to: NSPoint(x: x, y: 7.2))
            stem.line(to: NSPoint(x: x, y: 4))
            stem.lineWidth = 2
            stem.lineCapStyle = .round
            stem.stroke()
            NSBezierPath(ovalIn: NSRect(x: x - 1.15, y: 0.1, width: 2.3, height: 2.3)).fill()
        }
    }

    /// Clears an ellipse, so what is drawn there next stands apart from the shield.
    private static func cut(_ rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setBlendMode(.clear)
        context.fillEllipse(in: rect)
        context.restoreGState()
    }
}
