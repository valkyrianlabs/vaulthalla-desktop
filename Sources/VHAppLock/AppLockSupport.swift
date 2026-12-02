import Foundation

/// Why the app locked (``AppLock/lock(_:)``).
public enum AppLockTrigger: String, Sendable, CaseIterable {
    /// The app started (the initial state while the lock is on; never passed to ``AppLock/lock(_:)`` by the app).
    case launch
    /// The app is quitting.
    case quit
    /// The last of the app's windows closed; it may keep running in the menu bar.
    case lastWindowClosed
    /// No keyboard or pointer event reached the app for the idle period.
    case idle
    /// The screen locked.
    case screenLocked
    /// The Mac is going to sleep.
    case sleep
    /// Another user took over the screen (fast user switching).
    case userSwitched
    /// Lock Vaulthalla (the menu command).
    case command

    /// The Mac's own events: they also lock the sensitive views, with or without the app lock (as before the app lock
    /// existed).
    public var isSystem: Bool {
        switch self {
        case .screenLocked, .sleep, .userSwitched: true
        default: false
        }
    }

    /// Whether the next window to open asks at once. Not after the triggers that fire while the person may be away
    /// (idle, the screen locking, sleep, a user switch) or that the person chose (the command): a prompt would only wait
    /// on an empty desk, so those lock screens wait for Unlock (or for the app to be opened again).
    public var asksOnNextOpen: Bool {
        switch self {
        case .launch, .quit, .lastWindowClosed: true
        default: false
        }
    }
}

/// How long the app may go without a keyboard or pointer event before it locks.
public enum AppLockIdlePeriod: Int, CaseIterable, Sendable, Identifiable {
    case oneMinute = 1
    case fiveMinutes = 5
    case tenMinutes = 10
    case fifteenMinutes = 15
    case thirtyMinutes = 30
    case oneHour = 60
    /// Only the other triggers lock it.
    case never = 0

    public static let standard = AppLockIdlePeriod.tenMinutes

    public var id: Int { rawValue }

    public var duration: Duration? {
        self == .never ? nil : .seconds(rawValue * 60)
    }

    public var title: String {
        switch self {
        case .never: "Never"
        case .oneMinute: "1 minute"
        case .oneHour: "1 hour"
        default: "\(rawValue) minutes"
        }
    }
}

/// What one identity check came to. `Proof` is what the platform evaluated (an `LAContext` in the app), handed to
/// ``AppLock/onUnlock`` so later checks can reuse it.
public enum AppLockAuthOutcome<Proof> {
    case passed(Proof)
    /// The person, the app or the system cancelled: no reason is shown.
    case cancelled
    /// Anything else, with a one-line reason.
    case failed(String)
}

/// Whether the bundled MCP bridge pauses AI apps (``AppLockShare`` in VHCore).
public enum AppLockAgentPause: Sendable, Equatable {
    /// The pause switch or the app lock is off: the bridge behaves as it always has.
    case off
    /// The app is locked with the pause on: the bridge refuses every tool.
    case paused
    /// The app is unlocked with the pause on.
    case running
}

/// The idle timer's clock: time since an arbitrary origin, and sleeping. Injected so tests can move time by hand.
public protocol AppLockClock: Sendable {
    var now: Duration { get }
    func sleep(for duration: Duration) async throws
}

/// `ContinuousClock`, as offsets from when it was made.
public struct ContinuousAppLockClock: AppLockClock {
    private let origin = ContinuousClock.now

    public init() {}

    public var now: Duration { ContinuousClock.now - origin }

    public func sleep(for duration: Duration) async throws {
        try await ContinuousClock().sleep(for: duration)
    }
}

/// The settings behind ``AppLock``, in the app's preferences. All off by default, which is the app as it was before:
/// no lock, sensitive views shown without asking, AI apps never paused.
public enum AppLockPreferences {
    /// "Require an identity check when Vaulthalla opens" (Bool, default false).
    public static let enabledKey = "security.appLock.enabled"
    /// The idle period in minutes, 0 for Never (Int, default 10).
    public static let idleMinutesKey = "security.appLock.idleMinutes"
    /// "Pause AI apps while Vaulthalla is locked" (Bool, default false).
    public static let pauseAgentsKey = "security.appLock.pauseAgents"
    /// "Ask before showing Recovery Keys, Credentials and Access" (Bool, default false): SensitiveAccess's key, kept.
    public static let sensitiveViewsKey = "security.unlockForSensitiveViews"

    static func idlePeriod(in defaults: UserDefaults) -> AppLockIdlePeriod {
        guard let minutes = defaults.object(forKey: idleMinutesKey) as? Int else { return .standard }
        return AppLockIdlePeriod(rawValue: minutes) ?? .standard
    }
}
