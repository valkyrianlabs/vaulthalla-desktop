import SwiftUI

/// A status color. Only the backend decides which tone applies; a missing or unrecognized severity is `.unknown`,
/// which is never green.
nonisolated enum StatusTone: String, CaseIterable, Hashable, Sendable {
    case ok, info, warn, danger, unknown

    /// Maps a daemon severity or component status to its tone, mirroring the web console's `severityTone`.
    init(severity: String?) {
        switch severity?.lowercased() {
        case "healthy", "ok", "idle", "normal", "ready": self = .ok
        case "info", "syncing", "success": self = .info
        case "warning", "warn", "degraded", "pressured", "stale": self = .warn
        case "error", "critical", "failed", "saturated", "failing", "stalled", "diverged", "overdue": self = .danger
        default: self = .unknown
        }
    }

    var color: Color {
        switch self {
        case .ok: .statusOk
        case .info: .statusInfo
        case .warn: .statusWarn
        case .danger: .statusDanger
        case .unknown: .statusUnknown
        }
    }

    /// Each tone has its own shape, so nothing rests on telling the colors apart: a warning is a triangle, an error an
    /// octagon. `.unknown` is also the neutral tone ("Stopped", "Turned off"), hence a dash and not a question mark.
    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .info: "info.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .danger: "xmark.octagon.fill"
        case .unknown: "minus.circle"
        }
    }

    var soft: Color { color.opacity(0.12) }

    var line: Color {
        switch self {
        case .ok, .info: color.opacity(0.34)
        case .warn: color.opacity(0.36)
        case .danger: color.opacity(0.38)
        case .unknown: color.opacity(0.3)
        }
    }
}

/// The status mark: its tone's color and its tone's shape. `pulse` marks a transitional state (connecting): a dotted
/// circle, with a ring breathing around it. Hidden from VoiceOver, so put the status in words beside it or in the row's value.
struct StatusSymbol: View {
    var tone: StatusTone
    var size: CGFloat = 11
    var pulse = false

    @State private var expanded = false

    var body: some View {
        Image(systemName: pulse ? "circle.dotted" : tone.symbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(tone.color)
            // The shapes differ in width; one box keeps the words after them in line.
            .frame(width: size + 3, height: size + 3)
            .background {
                if pulse, let loop = Motion.loop {
                    Circle()
                        .strokeBorder(tone.color.opacity(expanded ? 0 : 0.6), lineWidth: 1)
                        .scaleEffect(expanded ? 1.6 : 0.8)
                        .animation(loop, value: expanded)
                        .onAppear { expanded = true }
                        .onDisappear { expanded = false }
                }
            }
            .accessibilityHidden(true)
    }
}

/// A status chip: always a symbol and a word, tinted by its tone (the web's `Badge`).
struct StatusBadge: View {
    var label: String
    var tone: StatusTone
    var pulse = false

    var body: some View {
        HStack(spacing: 5) {
            StatusSymbol(tone: tone, pulse: pulse)
            Text(label)
                .lineLimit(1)
        }
        .font(.secondaryText.weight(.medium))
        .foregroundStyle(tone.color)
        .padding(.leading, 7)
        .padding(.trailing, 10)
        .frame(height: 24)
        .background(tone.soft, in: Capsule())
        .overlay { Capsule().strokeBorder(tone.line, lineWidth: 1) }
        .accessibilityElement(children: .combine)
    }
}
