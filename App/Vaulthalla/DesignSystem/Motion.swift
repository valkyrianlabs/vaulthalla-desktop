import AppKit
import SwiftUI

/// The motion tokens, shared with the web console, and the app's one reading of Reduce Motion.
///
/// Motion explains a change of place, state or freshness; it never decorates a number. Say which of three things an
/// animation is, and Reduce Motion is taken care of:
/// - `move`: something changes place or size. Under Reduce Motion it is simply there.
/// - `fade`: something appears, leaves or changes colour. Under Reduce Motion it takes 80 ms at most.
/// - `loop`: a live marker. Under Reduce Motion there is none, so draw the still state.
enum Motion {
    enum Duration: Double, CaseIterable {
        case instant = 0.08
        case quick = 0.14
        case base = 0.22
        case slow = 0.32
        case long = 0.62
    }

    enum Curve: CaseIterable {
        /// For what arrives.
        case enter
        /// For what leaves.
        case exit
        /// A slight overshoot, for small controls only.
        case snap

        fileprivate var points: (Float, Float, Float, Float) {
            switch self {
            case .enter: (0.2, 0.8, 0.2, 1)
            case .exit: (0.4, 0, 1, 1)
            case .snap: (0.3, 1.3, 0.45, 1)
            }
        }
    }

    /// Whether the person asked for less motion. A view that reads it (or any animation here) follows a change at once.
    static var isReduced: Bool { ReduceMotionSetting.shared.isOn }

    static func move(_ duration: Duration = .base, _ curve: Curve = .enter) -> Animation? {
        isReduced ? nil : animation(duration, curve)
    }

    /// Nothing travels: less motion was asked for, nobody is in front of the app, or the Mac saves power.
    static var isStill: Bool { isReduced || !NSApp.isActive || ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// A `move` from one place of the window to another: the sidebar's rows, a page that arrives. Nil while ``isStill``.
    static func travel(_ duration: Duration = .base, _ curve: Curve = .enter) -> Animation? {
        isStill ? nil : animation(duration, curve)
    }

    static func fade(_ duration: Duration = .quick, _ curve: Curve = .enter) -> Animation {
        isReduced ? animation(.instant, curve) : animation(duration, curve)
    }

    /// A measured amount catching up with its latest reading.
    static var progress: Animation? { isReduced ? nil : .linear(duration: Duration.long.rawValue) }

    /// How far a move has come after `elapsed` seconds, 0 to 1: for what is placed frame by frame (``TitleTravel``).
    static func progress(after elapsed: Double, of duration: Duration, _ curve: Curve = .enter) -> Double {
        let (x1, y1, x2, y2) = curve.points
        return UnitCurve.bezier(startControlPoint: UnitPoint(x: Double(x1), y: Double(y1)),
                                endControlPoint: UnitPoint(x: Double(x2), y: Double(y2)))
            .value(at: min(max(elapsed / duration.rawValue, 0), 1))
    }

    /// The live marker's ring: one long breath out and a rest as long. Nil under Reduce Motion.
    static var loop: Animation? {
        isReduced ? nil : animation(.long, .enter).delay(Duration.long.rawValue).repeatForever(autoreverses: false)
    }

    /// The same rules for AppKit's animator proxies: a move under Reduce Motion takes no time.
    static func animateMove(_ duration: Duration = .base, _ curve: Curve = .enter, _ changes: () -> Void) {
        animate(for: isReduced ? 0 : duration.rawValue, curve, changes)
    }

    static func animateFade(_ duration: Duration = .quick, _ curve: Curve = .enter, _ changes: () -> Void) {
        animate(for: isReduced ? Duration.instant.rawValue : duration.rawValue, curve, changes)
    }

    private static func animate(for seconds: Double, _ curve: Curve, _ changes: () -> Void) {
        let (x1, y1, x2, y2) = curve.points
        NSAnimationContext.runAnimationGroup { context in
            context.duration = seconds
            context.timingFunction = CAMediaTimingFunction(controlPoints: x1, y1, x2, y2)
            changes()
        }
    }

    private static func animation(_ duration: Duration, _ curve: Curve) -> Animation {
        let (x1, y1, x2, y2) = curve.points
        return .timingCurve(Double(x1), Double(y1), Double(x2), Double(y2), duration: duration.rawValue)
    }
}

/// The system's Reduce Motion switch, observable, so AppKit code and model methods read it like views do.
@Observable
private final class ReduceMotionSetting {
    static let shared = ReduceMotionSetting()

    private(set) var isOn = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    private init() {
        // For the life of the app: the shared instance is never released.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                ReduceMotionSetting.shared.isOn = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
        }
    }
}
