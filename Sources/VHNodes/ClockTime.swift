/// Monotonic time and sleeping on one clock, without the clock's type in the signature: the continuous clock in the
/// app, a manual one in tests, so a deadline or a polling interval passes when the test moves the clock.
struct ClockTime: Sendable {
    /// Time since this value was made.
    let now: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void

    init<C: Clock>(_ clock: C) where C.Duration == Duration {
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }
}
