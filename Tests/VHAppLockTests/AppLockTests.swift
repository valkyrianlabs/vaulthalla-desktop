import Foundation
import Testing
@testable import VHAppLock

/// What a passed check evaluated (the app's `LAContext`).
final class FakeProof {
    let number: Int
    init(_ number: Int) { self.number = number }
}

/// The identity check: answers from a queue, or holds the answer until ``release(_:)`` (a prompt that is up).
/// A release that comes before the check is asked is kept for it, so a held check always gets its answer and a test
/// can never wait on one forever (a check that wasn't up yet fails the test's `isHolding` expectation instead).
@MainActor
final class FakeChecks {
    var queued: [AppLockAuthOutcome<FakeProof>] = []
    var holds = false
    private(set) var reasons: [String] = []
    private var held: CheckedContinuation<AppLockAuthOutcome<FakeProof>, Never>?
    private var early: AppLockAuthOutcome<FakeProof>?
    private var passes = 0

    var isHolding: Bool { held != nil }

    func authenticate(_ reason: String) async -> AppLockAuthOutcome<FakeProof> {
        reasons.append(reason)
        if holds {
            if let early {
                self.early = nil
                return early
            }
            return await withCheckedContinuation { held = $0 }
        }
        if !queued.isEmpty { return queued.removeFirst() }
        passes += 1
        return .passed(FakeProof(passes))
    }

    func release(_ outcome: sending AppLockAuthOutcome<FakeProof>) {
        guard let continuation = held else {
            early = outcome
            return
        }
        held = nil
        continuation.resume(returning: outcome)
    }
}

/// Time moved by hand: sleepers wake when ``advance(by:)`` passes their deadline.
final class ManualClock: AppLockClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration = .zero
    private var sleepers: [(deadline: Duration, id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    var now: Duration { lock.withLock { current } }
    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelled = lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    sleepers.append((current + duration, id, continuation))
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: index).continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            current += duration
            let due = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return due.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
    }
}

/// Lets tasks on the main actor run (the idle timer, a held check finishing). Bounded: a task that hasn't got there
/// by then shows up as a failed expectation, never as a wait.
@MainActor
func settle() async {
    for _ in 0..<50 { await Task.yield() }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct AppLockTests {
    let suite: String
    let defaults: UserDefaults
    let clock = ManualClock()
    let checks = FakeChecks()

    init() {
        suite = "AppLockTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    private func makeLock(enabled: Bool = true, idleMinutes: Int? = nil, pause: Bool = false,
                          sensitive: Bool = false) -> AppLock<FakeProof> {
        defaults.set(enabled, forKey: AppLockPreferences.enabledKey)
        if let idleMinutes { defaults.set(idleMinutes, forKey: AppLockPreferences.idleMinutesKey) }
        defaults.set(pause, forKey: AppLockPreferences.pauseAgentsKey)
        defaults.set(sensitive, forKey: AppLockPreferences.sensitiveViewsKey)
        let checks = self.checks
        return AppLock(defaults: defaults, clock: clock) { reason in await checks.authenticate(reason) }
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: Default off

    /// Worth: the app locking, asking, pausing agents or running an idle timer while the lock is off (the default).
    @Test func offByDefaultNothingLocksAndNothingAsks() async {
        defer { cleanUp() }
        let lock = AppLock<FakeProof>(defaults: defaults, clock: clock) { _ in .cancelled }
        #expect(!lock.isEnabled && lock.state == .unlocked && !lock.isLocked)
        #expect(lock.idlePeriod == .tenMinutes)
        #expect(!lock.pausesAgents && !lock.sensitiveViewsRequired && lock.sensitiveViewsOpen)
        #expect(lock.agentPause == .off)
        for trigger in AppLockTrigger.allCases { lock.lock(trigger) }
        await lock.windowOpened()
        #expect(lock.state == .unlocked && !lock.canLock)
        #expect(lock.idleRemaining == nil)
    }

    // MARK: Opening

    /// Worth: a launch with the lock on not starting locked, asking more than once, or the unlock hook missing the proof.
    @Test func launchesLockedAndTheFirstWindowAsksOnce() async {
        defer { cleanUp() }
        let lock = makeLock()
        var unlocked: [Int] = []
        lock.onUnlock = { unlocked.append($0.number) }
        #expect(lock.isLocked && lock.state == .locked)

        await lock.windowOpened()
        #expect(lock.state == .unlocked && !lock.isLocked)
        #expect(unlocked == [1], "the hook gets the evaluated proof")
        #expect(checks.reasons == [AppLock<FakeProof>.unlockReason])

        await lock.windowOpened()  // Settings opening next: nothing more to ask
        #expect(checks.reasons.count == 1)
    }

    /// Worth: a cancel shown as a failure, a window re-prompting after a cancel, or a failure reason not cleared on success.
    @Test func cancellingLeavesItLockedWithoutAReasonAndOpeningAgainDoesNotNag() async {
        defer { cleanUp() }
        let lock = makeLock()
        checks.queued = [.cancelled]
        await lock.windowOpened()
        #expect(lock.state == .locked && lock.problem == nil)
        await lock.windowOpened()
        #expect(checks.reasons.count == 1, "a window asks once per lock; then it's the Unlock button")

        checks.queued = [.failed("Touch ID is locked out.")]
        #expect(await lock.unlock() == false)
        #expect(lock.state == .locked && lock.problem == "Touch ID is locked out.")

        #expect(await lock.unlock())
        #expect(lock.state == .unlocked && lock.problem == nil)
    }

    /// Worth: two identity prompts at once (a second Unlock or sensitive-view check while one is up).
    @Test func oneCheckAtATime() async {
        defer { cleanUp() }
        let lock = makeLock(sensitive: true)
        checks.holds = true
        let first = Task { await lock.unlock() }
        await settle()
        #expect(lock.state == .unlocking && checks.isHolding)
        #expect(await lock.unlock() == false, "a second Unlock while the prompt is up does nothing")
        #expect(await lock.unlockSensitiveViews() == false)
        checks.release(.passed(FakeProof(7)))
        #expect(await first.value)
        #expect(lock.state == .unlocked)
        #expect(checks.reasons.count == 1)
    }

    /// Worth: a check answered after the app locked again unlocking it, or the prompt not taken down on lock.
    @Test func lockingWhileACheckIsUpDiscardsItsAnswer() async {
        defer { cleanUp() }
        let lock = makeLock()
        var cancelled = 0
        var locks: [AppLockTrigger] = []
        lock.cancelAuthentication = { cancelled += 1 }
        lock.onLock = { locks.append($0) }
        checks.holds = true
        let attempt = Task { await lock.unlock() }
        await settle()
        lock.lock(.screenLocked)
        #expect(lock.state == .locked && cancelled == 1)
        checks.release(.passed(FakeProof(1)))
        #expect(await attempt.value == false)
        #expect(lock.state == .locked, "a check that finishes after the app locked again never unlocks it")
        #expect(locks.isEmpty, "onLock is for an unlocked app locking")
    }

    /// Worth: reopening the app not asking after Lock, or an open window asking by itself after Lock.
    @Test func reopeningAsksWhateverLockedIt() async {
        defer { cleanUp() }
        let lock = makeLock()
        await lock.windowOpened()
        lock.lock(.command)
        await lock.windowOpened()
        #expect(lock.state == .locked && checks.reasons.count == 1, "a window still open after Lock doesn't ask by itself")
        await lock.reopened()
        #expect(lock.state == .unlocked && checks.reasons.count == 2)
    }

    // MARK: Locking again

    /// Worth: a lock trigger that leaves the app unlocked or isn't reported to onLock.
    @Test func everyTriggerLocksAnUnlockedApp() async {
        defer { cleanUp() }
        let lock = makeLock()
        var locks: [AppLockTrigger] = []
        lock.onLock = { locks.append($0) }
        let triggers: [AppLockTrigger] = [.quit, .lastWindowClosed, .idle, .screenLocked, .sleep, .userSwitched, .command]
        for trigger in triggers {
            await lock.reopened()
            #expect(lock.state == .unlocked && lock.canLock)
            lock.lock(trigger)
            #expect(lock.state == .locked && lock.lastTrigger == trigger)
        }
        #expect(locks == triggers)
    }

    /// Worth: the next window not asking after the last one closed while already locked.
    @Test func theLastWindowClosingMakesTheNextOpeningAsk() async {
        defer { cleanUp() }
        let lock = makeLock()
        await lock.windowOpened()
        lock.lock(.idle)
        lock.lock(.lastWindowClosed)  // locked already: the next opening asks all the same
        await lock.windowOpened()
        #expect(lock.state == .unlocked && checks.reasons.count == 2)

        lock.lock(.lastWindowClosed)
        await lock.windowOpened()
        #expect(lock.state == .unlocked && checks.reasons.count == 3)
    }

    /// Worth: the idle timer locking early (ignoring activity), late, or leaving a timer behind.
    @Test func idleLocksAfterThePeriodWithoutActivity() async {
        defer { cleanUp() }
        let lock = makeLock()  // the default: 10 minutes
        var locks: [AppLockTrigger] = []
        lock.onLock = { locks.append($0) }
        await lock.windowOpened()
        await settle()
        #expect(lock.idleRemaining == .seconds(600) && clock.sleeperCount == 1)

        clock.advance(by: .seconds(400))
        lock.noteActivity()  // a key press at 400 s: the period starts over
        clock.advance(by: .seconds(200))
        await settle()
        #expect(lock.state == .unlocked, "600 s since unlock, but only 200 s since the last event")
        #expect(lock.idleRemaining == .seconds(400))

        clock.advance(by: .seconds(399))
        await settle()
        #expect(lock.state == .unlocked)
        clock.advance(by: .seconds(1))
        await settle()
        #expect(lock.state == .locked && lock.lastTrigger == .idle && locks == [.idle])
        #expect(clock.sleeperCount == 0)
    }

    /// Worth: a shorter period not applied at once, or Never still locking or keeping a timer.
    @Test func idlePeriodChangesApplyNowAndNeverStopsTheTimer() async {
        defer { cleanUp() }
        let lock = makeLock(idleMinutes: 30)
        #expect(lock.idlePeriod == .thirtyMinutes)
        await lock.windowOpened()
        clock.advance(by: .seconds(90))
        lock.setIdlePeriod(.oneMinute)
        await settle()
        #expect(lock.state == .locked && lock.lastTrigger == .idle, "already idle longer than the new period")
        #expect(defaults.integer(forKey: AppLockPreferences.idleMinutesKey) == 1)

        lock.setIdlePeriod(.never)
        await lock.reopened()
        await settle()
        #expect(lock.idleRemaining == nil && clock.sleeperCount == 0)
        clock.advance(by: .seconds(100_000))
        await settle()
        #expect(lock.state == .unlocked)
        #expect(defaults.integer(forKey: AppLockPreferences.idleMinutesKey) == 0)
    }

    /// Worth: an unknown stored period breaking the setting instead of falling back to the default.
    @Test func anUnknownIdleSettingFallsBackToTenMinutes() {
        defer { cleanUp() }
        #expect(makeLock(idleMinutes: 7).idlePeriod == .tenMinutes)
        #expect(AppLockIdlePeriod.allCases.map(\.rawValue) == [1, 5, 10, 15, 30, 60, 0])
        #expect(AppLockIdlePeriod.never.title == "Never" && AppLockIdlePeriod.oneMinute.title == "1 minute")
    }

    // MARK: Settings

    /// Worth: the app lock turned on or off without a passing identity check.
    @Test func turningTheLockOnOrOffTakesACheck() async {
        defer { cleanUp() }
        let lock = makeLock(enabled: false)
        var unlocked: [Int] = []
        lock.onUnlock = { unlocked.append($0.number) }

        checks.queued = [.cancelled]
        #expect(await lock.setEnabled(true) == false)
        #expect(!lock.isEnabled && !defaults.bool(forKey: AppLockPreferences.enabledKey))

        #expect(await lock.setEnabled(true))
        #expect(lock.isEnabled && lock.state == .unlocked && defaults.bool(forKey: AppLockPreferences.enabledKey))
        #expect(unlocked == [1], "turning it on is an unlock: the hook gets that check")
        await settle()
        #expect(lock.idleRemaining == .seconds(600))

        checks.queued = [.failed("No biometrics or password.")]
        #expect(await lock.setEnabled(false) == false)
        #expect(lock.isEnabled && lock.settingsProblem == "No biometrics or password.")

        #expect(await lock.setEnabled(false))
        #expect(!lock.isEnabled && lock.state == .unlocked && lock.settingsProblem == nil)
        await settle()
        #expect(lock.idleRemaining == nil && clock.sleeperCount == 0)
    }

    // MARK: Sensitive views

    /// Worth: the sensitive-view gate changing behaviour with the app lock off, or turned off without a check.
    @Test func sensitiveViewsBehaveAsBeforeWithTheAppLockOff() async {
        defer { cleanUp() }
        let lock = makeLock(enabled: false, sensitive: true)
        #expect(!lock.sensitiveViewsOpen)
        checks.queued = [.failed("Try again.")]
        #expect(await lock.unlockSensitiveViews() == false)
        #expect(lock.sensitiveProblem == "Try again.")
        #expect(await lock.unlockSensitiveViews())
        #expect(lock.sensitiveViewsOpen && lock.sensitiveProblem == nil)
        #expect(checks.reasons.last == AppLock<FakeProof>.sensitiveReason)

        lock.lock(.lastWindowClosed)
        lock.lock(.idle)
        #expect(lock.sensitiveViewsOpen, "only the Mac's own events lock them while the app lock is off")
        lock.lock(.sleep)
        #expect(!lock.sensitiveViewsOpen)

        // Off asks first (they're locked now), on doesn't.
        checks.queued = [.cancelled]
        await lock.setSensitiveViewsRequired(false)
        #expect(lock.sensitiveViewsRequired)
        await lock.setSensitiveViewsRequired(false)
        #expect(!lock.sensitiveViewsRequired && !defaults.bool(forKey: AppLockPreferences.sensitiveViewsKey))
        let asked = checks.reasons.count
        await lock.setSensitiveViewsRequired(true)
        #expect(lock.sensitiveViewsRequired && !lock.sensitiveViewsOpen && checks.reasons.count == asked)
    }

    /// Worth: a second prompt for sensitive views right after unlocking the app, or them staying open after a lock.
    @Test func anUnlockedAppLockOpensTheSensitiveViewsWithoutASecondCheck() async {
        defer { cleanUp() }
        let lock = makeLock(sensitive: true)
        #expect(!lock.sensitiveViewsOpen)
        await lock.windowOpened()
        #expect(lock.sensitiveViewsOpen)
        #expect(await lock.unlockSensitiveViews())
        #expect(checks.reasons.count == 1)

        await lock.setSensitiveViewsRequired(false)
        #expect(!lock.sensitiveViewsRequired && checks.reasons.count == 1, "turning it off needs no second check either")
        await lock.setSensitiveViewsRequired(true)

        lock.lock(.idle)
        #expect(!lock.sensitiveViewsOpen)
    }

    // MARK: AI apps

    /// Worth: AI apps paused without both switches on, or left running while locked with them on.
    @Test func agentsPauseOnlyWhileLockedWithBothSwitchesOn() async {
        defer { cleanUp() }
        let lock = makeLock(enabled: false)
        var published: [AppLockAgentPause] = []
        lock.onAgentPauseChange = { published.append($0) }
        lock.activate()
        #expect(published == [.off])

        lock.setPausesAgents(true)
        #expect(published == [.off], "nothing to pause without the app lock")
        #expect(await lock.setEnabled(true))
        #expect(published == [.off, .running])
        lock.lock(.idle)
        #expect(published == [.off, .running, .paused])
        await lock.reopened()
        #expect(published.last == .running)
        lock.lock(.quit)
        #expect(published.last == .paused)
        lock.setPausesAgents(false)
        #expect(published.last == .off && !defaults.bool(forKey: AppLockPreferences.pauseAgentsKey))
    }

    /// Worth: AI apps running between launch and the first unlock with the pause on.
    @Test func aLaunchWithThePauseOnPublishesPaused() {
        defer { cleanUp() }
        let lock = makeLock(pause: true)
        var published: [AppLockAgentPause] = []
        lock.onAgentPauseChange = { published.append($0) }
        lock.activate()
        #expect(published == [.paused])
    }
}
