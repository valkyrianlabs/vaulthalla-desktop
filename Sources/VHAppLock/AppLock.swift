public import Foundation
public import Observation

/// Vaulthalla Desktop's identity gates on this Mac, in one model (Settings ▸ Security):
///
/// - **The app lock** ("Require an identity check when Vaulthalla opens", off by default). On, the app starts locked;
///   every window shows a lock screen and the menu bar panel shows "Locked" until one identity check passes. It locks
///   again when the app quits, when its last window closes, after the idle period without a keyboard or pointer event,
///   when the screen locks, the Mac sleeps or another user takes over the screen, and on Lock Vaulthalla.
/// - **The sensitive views** (Recovery Keys, Credentials, Access, Lockboxes; off by default), which ask before they
///   show and lock again on the Mac's own events. While the app lock is on and unlocked they don't ask a second time.
/// - **Pausing AI apps** while the app is locked (off by default; only meaningful with the app lock on), published
///   through ``onAgentPauseChange`` for the bundled MCP bridge.
///
/// States: ``State/locked``, ``State/unlocking`` (a check is up) and ``State/unlocked``. With the app lock off the
/// state is always unlocked and only the sensitive views lock. Gating is views only: nothing here stops sessions,
/// sync, the File Provider extension or the background agent, and nothing waits on it.
///
/// The platform half comes from the app: the identity check (`authenticate`, LocalAuthentication there), the event
/// monitor (``noteActivity()``) and the Mac's events (``lock(_:)``). Time comes from an injected ``AppLockClock``.
///
/// The seam for node identity checks: ``onUnlock`` receives the evaluated `Proof` (the app's `LAContext`) after every
/// successful unlock, so later signatures can reuse that one authentication; ``onLock`` is called whenever an unlocked
/// app locks.
@MainActor
@Observable
public final class AppLock<Proof> {
    public enum State: Sendable, Equatable {
        case locked
        case unlocking
        case unlocked
    }

    /// One identity check: Touch ID, an Apple Watch or the Mac's password in the app. `reason` completes "Vaulthalla
    /// is trying to …".
    public typealias Authenticate = @MainActor (_ reason: String) async -> AppLockAuthOutcome<Proof>

    public static var unlockReason: String { "unlock Vaulthalla" }
    public static var sensitiveReason: String { "show recovery keys, credentials and access settings" }

    /// The app lock's state; always ``State/unlocked`` while the app lock is off.
    public private(set) var state: State
    /// Why the last unlock failed, other than a cancel. Cleared by the next attempt or lock.
    public private(set) var problem: String?
    /// What locked the app last (nil before anything did, including a launch with the lock on).
    public private(set) var lastTrigger: AppLockTrigger?
    /// "Require an identity check when Vaulthalla opens".
    public private(set) var isEnabled: Bool
    public private(set) var idlePeriod: AppLockIdlePeriod
    /// "Pause AI apps while Vaulthalla is locked".
    public private(set) var pausesAgents: Bool
    /// "Ask before showing Recovery Keys, Credentials and Access".
    public private(set) var sensitiveViewsRequired: Bool
    /// Whether the sensitive views were unlocked on their own (with the app lock off, or before it was turned on).
    public private(set) var sensitiveViewsUnlocked = false
    /// Why the last sensitive-view unlock failed, other than a cancel.
    public private(set) var sensitiveProblem: String?
    /// Why the last change in Settings ▸ Security that needed a check didn't happen, other than a cancel.
    public private(set) var settingsProblem: String?
    /// Whether an identity check is up (one at a time).
    public private(set) var isAuthenticating = false

    /// Called after every successful unlock (including turning the app lock on, which takes a check) with what the
    /// check evaluated. Awaited by ``unlock()``, after the windows have already unlocked.
    @ObservationIgnored public var onUnlock: (@MainActor (Proof) async -> Void)?
    /// Called when an unlocked app locks, with why.
    @ObservationIgnored public var onLock: (@MainActor (AppLockTrigger) -> Void)?
    /// Called when ``agentPause`` changes, and once from ``activate()``: the app writes it where the bridge reads it.
    @ObservationIgnored public var onAgentPauseChange: (@MainActor (AppLockAgentPause) -> Void)?
    /// Called when the app locks while a check is up, so the platform can take its prompt down.
    @ObservationIgnored public var cancelAuthentication: (@MainActor () -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let clock: any AppLockClock
    @ObservationIgnored private let authenticate: Authenticate
    /// When the last keyboard or pointer event reached the app. Not observed: it changes on every event.
    @ObservationIgnored private var lastActivity: Duration
    /// Bumped on every lock, so a check that finishes after the app locked again is discarded.
    @ObservationIgnored private var episode = 0
    /// Whether the next window to open asks at once (``AppLockTrigger/asksOnNextOpen``).
    @ObservationIgnored private var asksOnOpen: Bool
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var publishedPause: AppLockAgentPause?

    public init(defaults: UserDefaults = .standard, clock: any AppLockClock = ContinuousAppLockClock(),
                authenticate: @escaping Authenticate) {
        self.defaults = defaults
        self.clock = clock
        self.authenticate = authenticate
        let enabled = defaults.bool(forKey: AppLockPreferences.enabledKey)
        isEnabled = enabled
        idlePeriod = AppLockPreferences.idlePeriod(in: defaults)
        pausesAgents = defaults.bool(forKey: AppLockPreferences.pauseAgentsKey)
        sensitiveViewsRequired = defaults.bool(forKey: AppLockPreferences.sensitiveViewsKey)
        state = enabled ? .locked : .unlocked
        asksOnOpen = enabled
        lastActivity = clock.now
    }

    isolated deinit {
        idleTask?.cancel()
    }

    // MARK: What the app shows

    /// Whether windows show the lock screen (and the menu bar panel shows "Locked").
    public var isLocked: Bool { isEnabled && state != .unlocked }

    /// Whether Lock Vaulthalla can do anything now.
    public var canLock: Bool { isEnabled && state == .unlocked }

    /// Whether the sensitive views show now.
    public var sensitiveViewsOpen: Bool {
        !sensitiveViewsRequired || sensitiveViewsUnlocked || (isEnabled && state == .unlocked)
    }

    /// What the bundled MCP bridge should do.
    public var agentPause: AppLockAgentPause {
        guard isEnabled, pausesAgents else { return .off }
        return state == .unlocked ? .running : .paused
    }

    /// How long until the idle timer locks the app; nil while it isn't running.
    public var idleRemaining: Duration? {
        guard isEnabled, state == .unlocked, let period = idlePeriod.duration else { return nil }
        return lastActivity + period - clock.now
    }

    /// Publishes the current ``agentPause`` once (call after the hooks are set, at launch).
    public func activate() {
        publishedPause = nil
        publishAgentPause()
    }

    // MARK: Unlocking

    /// Asks once and unlocks when the check passes. True when unlocked (or nothing to unlock); false while a check is
    /// already up, after a cancel, a failure (``problem``), or when the app locked again meanwhile.
    @discardableResult
    public func unlock() async -> Bool {
        guard isEnabled, state != .unlocked else { return true }
        guard state == .locked, !isAuthenticating else { return false }
        state = .unlocking
        problem = nil
        asksOnOpen = false
        let episode = self.episode
        let outcome = await check(Self.unlockReason)
        guard episode == self.episode, isEnabled, state == .unlocking else { return false }
        switch outcome {
        case .passed(let proof):
            state = .unlocked
            lastActivity = clock.now
            publishAgentPause()
            startIdleTimer()
            await onUnlock?(proof)
            return true
        case .cancelled:
            state = .locked
            return false
        case .failed(let reason):
            state = .locked
            problem = reason
            return false
        }
    }

    /// A window opened (the main window or Settings): asks at once if this lock hasn't asked yet and its trigger was
    /// one after which opening the app should ask (launch, quit, the last window closing).
    public func windowOpened() async {
        guard isEnabled, state == .locked, asksOnOpen else { return }
        await unlock()
    }

    /// The person opened the app again (the Dock, Finder, Spotlight) while it runs: asks at once whatever locked it.
    public func reopened() async {
        guard isEnabled, state == .locked else { return }
        await unlock()
    }

    // MARK: Locking

    /// Locks for `trigger`. The Mac's own events (``AppLockTrigger/isSystem``) also lock the sensitive views with the
    /// app lock off; every other trigger does nothing then.
    public func lock(_ trigger: AppLockTrigger) {
        if trigger.isSystem { sensitiveViewsUnlocked = false }
        guard isEnabled else { return }
        if state == .locked {
            // Locked already (say, idle); the last window closing still makes the next opening ask.
            if trigger.asksOnNextOpen { asksOnOpen = true }
            return
        }
        let wasUnlocked = state == .unlocked
        episode += 1
        state = .locked
        problem = nil
        lastTrigger = trigger
        asksOnOpen = trigger.asksOnNextOpen
        sensitiveViewsUnlocked = false
        idleTask?.cancel()
        idleTask = nil
        if !wasUnlocked { cancelAuthentication?() }
        publishAgentPause()
        if wasUnlocked { onLock?(trigger) }
    }

    /// A keyboard or pointer event reached the app.
    public func noteActivity() {
        lastActivity = clock.now
    }

    /// Locks if the idle period has passed (the timer does this on its own; also safe to call any time).
    public func checkIdle() {
        if let remaining = idleRemaining, remaining <= .zero { lock(.idle) }
    }

    private func startIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
        guard idleRemaining != nil else { return }
        let clock = self.clock
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.idleRemaining else { return }
                if remaining <= .zero {
                    self?.lock(.idle)
                    return
                }
                do { try await clock.sleep(for: remaining) } catch { return }
            }
        }
    }

    // MARK: Settings ▸ Security

    /// Turning the app lock on or off takes one check, so nobody at an unattended Mac can drop it and the person turning
    /// it on knows the check works here. On leaves the app unlocked (that check counts, and ``onUnlock`` gets it).
    @discardableResult
    public func setEnabled(_ enabled: Bool) async -> Bool {
        guard enabled != isEnabled else { return true }
        settingsProblem = nil
        let outcome = await check(enabled ? "ask for an identity check when Vaulthalla opens"
                                          : "stop asking for an identity check when Vaulthalla opens")
        guard enabled != isEnabled else { return true }
        let proof: Proof
        switch outcome {
        case .passed(let passed): proof = passed
        case .cancelled: return false
        case .failed(let reason):
            settingsProblem = reason
            return false
        }
        isEnabled = enabled
        defaults.set(enabled, forKey: AppLockPreferences.enabledKey)
        episode += 1
        state = .unlocked
        problem = nil
        asksOnOpen = false
        lastActivity = clock.now
        publishAgentPause()
        startIdleTimer()
        if enabled {
            await onUnlock?(proof)
        } else {
            idleTask?.cancel()
            idleTask = nil
        }
        return true
    }

    public func setIdlePeriod(_ period: AppLockIdlePeriod) {
        guard period != idlePeriod else { return }
        idlePeriod = period
        defaults.set(period.rawValue, forKey: AppLockPreferences.idleMinutesKey)
        if state == .unlocked { startIdleTimer() }
    }

    public func setPausesAgents(_ pauses: Bool) {
        guard pauses != pausesAgents else { return }
        pausesAgents = pauses
        defaults.set(pauses, forKey: AppLockPreferences.pauseAgentsKey)
        publishAgentPause()
    }

    /// Turning the sensitive-view gate on locks those views now; turning it off asks first unless they are open by a
    /// check already (their own, or the unlocked app lock's), so nobody at an unlocked Mac can drop it.
    public func setSensitiveViewsRequired(_ required: Bool) async {
        guard required != sensitiveViewsRequired else { return }
        settingsProblem = nil
        if !required, !sensitiveViewsUnlocked, !(isEnabled && state == .unlocked) {
            switch await check("stop asking before showing sensitive views") {
            case .passed: break
            case .cancelled: return
            case .failed(let reason):
                settingsProblem = reason
                return
            }
        }
        sensitiveViewsRequired = required
        sensitiveViewsUnlocked = false
        defaults.set(required, forKey: AppLockPreferences.sensitiveViewsKey)
    }

    /// Asks before showing the sensitive views. True once they are open.
    @discardableResult
    public func unlockSensitiveViews() async -> Bool {
        if sensitiveViewsOpen { return true }
        sensitiveProblem = nil
        switch await check(Self.sensitiveReason) {
        case .passed:
            sensitiveViewsUnlocked = true
            return true
        case .cancelled:
            return false
        case .failed(let reason):
            sensitiveProblem = reason
            return false
        }
    }

    // MARK: Internals

    /// One check at a time: a second request while one is up is treated as cancelled.
    private func check(_ reason: String) async -> AppLockAuthOutcome<Proof> {
        guard !isAuthenticating else { return .cancelled }
        isAuthenticating = true
        defer { isAuthenticating = false }
        return await authenticate(reason)
    }

    private func publishAgentPause() {
        let pause = agentPause
        guard pause != publishedPause else { return }
        publishedPause = pause
        onAgentPauseChange?(pause)
    }
}
