import CoreFoundation
import Dispatch
import os
import Synchronization
import VHCore

/// Logs when the main thread stops answering, and when it answers again (issue #156: a blank window where it wasn't
/// known whether the app was hung or drawing nothing). A timer off the main thread asks the main run loop for a beat every
/// ``interval``, one beat at a time, and ``MainThreadStallDetector`` decides. The run loop and not the main queue: a dialog that
/// runs its own loop from a block of that queue, as the updater's "You're up to date" does, holds the queue for as long as it is
/// open, while the thread answers every click. It runs only while the app is active with
/// a visible window (``AppModel/setAppActive(_:)``), so it costs nothing in the background.
///
/// `log show --predicate 'subsystem == "sh.vaulthalla.app" AND category == "watchdog"'` lists what it saw.
nonisolated final class MainThreadWatchdog: Sendable {
    static let interval: Duration = .seconds(2)
    static let threshold: Duration = .seconds(5)
    /// Twice the interval and more: the timer itself didn't run, so the process was suspended.
    static let suspendedGap: Duration = .seconds(10)

    private struct State {
        var timer: (any DispatchSourceTimer)?
        var detector = MainThreadStallDetector(threshold: MainThreadWatchdog.threshold,
                                               suspendedGap: MainThreadWatchdog.suspendedGap)
        var lastAnswer: Duration = .zero
        var waitingForAnswer = false
    }

    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "watchdog")
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "sh.vaulthalla.app.watchdog", qos: .utility)
    private let start = ContinuousClock.now

    private var now: Duration { ContinuousClock.now - start }

    /// Starts or stops watching. Idempotent.
    func setRunning(_ running: Bool) {
        state.withLock { state in
            if running {
                guard state.timer == nil else { return }
                let now = now
                state.detector = MainThreadStallDetector(threshold: Self.threshold, suspendedGap: Self.suspendedGap)
                state.lastAnswer = now
                state.waitingForAnswer = false
                let timer = DispatchSource.makeTimerSource(queue: queue)
                let interval = DispatchTimeInterval.seconds(Int(Self.interval.components.seconds))
                timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(500))
                timer.setEventHandler { [weak self] in self?.tick() }
                state.timer = timer
                timer.resume()
            } else {
                state.timer?.cancel()
                state.timer = nil
            }
        }
    }

    private func tick() {
        let now = now
        let (report, ask) = state.withLock { state -> (MainThreadStallDetector.Report?, Bool) in
            guard state.timer != nil else { return (nil, false) }
            let report = state.detector.tick(now: now, lastAnswer: state.lastAnswer)
            let ask = !state.waitingForAnswer
            state.waitingForAnswer = true
            return (report, ask)
        }
        if ask {
            // In the modes of dialogs, menus and scrolling too.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak self] in
                guard let self else { return }
                let answered = self.now
                self.state.withLock { state in
                    state.lastAnswer = answered
                    state.waitingForAnswer = false
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        switch report {
        case .stalled(let silence):
            Self.log.fault("Main thread unresponsive for \(Self.seconds(silence), privacy: .public) s")
        case .recovered(let silence):
            Self.log.error("Main thread answered again after \(Self.seconds(silence), privacy: .public) s")
        case nil:
            break
        }
    }

    private static func seconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.1f", Double(seconds) + Double(attoseconds) / 1e18)
    }
}
