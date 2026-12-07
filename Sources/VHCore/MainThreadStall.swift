import Foundation

/// Tells a main thread that stopped answering from a process that was merely suspended (issue #156: a blank window
/// with no hang report, where it wasn't known whether the app was hung or drawing nothing).
///
/// A watchdog off the main thread feeds it every tick with when the main thread last answered. It reports a stall
/// once, when the main thread has been silent for longer than ``threshold`` while the watchdog kept ticking, and a
/// recovery once the main thread answers again. A gap between two ticks longer than ``suspendedGap`` means the whole
/// process wasn't running (the Mac slept, App Nap): silence from before it doesn't count.
///
/// Times are offsets from any fixed start (the watchdog's clock); nothing here reads a clock.
public struct MainThreadStallDetector: Sendable, Equatable {
    public enum Report: Equatable, Sendable {
        /// The main thread hasn't answered for this long.
        case stalled(for: Duration)
        /// It answered again after being silent this long.
        case recovered(after: Duration)
    }

    public let threshold: Duration
    public let suspendedGap: Duration

    private var lastTick: Duration?
    /// Silence is counted from the later of the last answer and this (the end of a suspension).
    private var countFrom: Duration = .zero
    /// Where the silence that was reported began, while it lasts.
    private var stalledFrom: Duration?

    public init(threshold: Duration, suspendedGap: Duration) {
        self.threshold = threshold
        self.suspendedGap = suspendedGap
    }

    /// One watchdog tick at `now`, with when the main thread last answered.
    public mutating func tick(now: Duration, lastAnswer: Duration) -> Report? {
        defer { lastTick = now }
        if let lastTick, now - lastTick > suspendedGap {
            // The watchdog didn't run either: the process was suspended. Start counting again.
            countFrom = now
            stalledFrom = nil
            return nil
        }
        let from = max(lastAnswer, countFrom)
        if let stalledFrom {
            guard lastAnswer > stalledFrom else { return nil }
            self.stalledFrom = nil
            return .recovered(after: lastAnswer - stalledFrom)
        }
        let silence = now - from
        guard silence > threshold else { return nil }
        stalledFrom = from
        return .stalled(for: silence)
    }
}
