import Testing
import VHCore

@Suite struct MainThreadStallTests {
    private func detector() -> MainThreadStallDetector {
        MainThreadStallDetector(threshold: .seconds(5), suspendedGap: .seconds(10))
    }

    /// Worth: the watchdog staying silent through a hung main thread (the one fact issue #156 lacked), or logging the
    /// same stall on every tick.
    @Test func reportsAStallOnceAndItsRecovery() {
        var stall = detector()
        #expect(stall.tick(now: .seconds(2), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(4), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(6), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(8), lastAnswer: .seconds(2)) == .stalled(for: .seconds(6)))
        #expect(stall.tick(now: .seconds(10), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(12), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(14), lastAnswer: .seconds(13)) == .recovered(after: .seconds(11)))
        #expect(stall.tick(now: .seconds(16), lastAnswer: .seconds(15)) == nil)
    }

    /// Worth: every sleep and wake (or App Nap) logged as a hang, which would bury the real one.
    @Test func aSuspendedProcessIsNotAStall() {
        var stall = detector()
        #expect(stall.tick(now: .seconds(2), lastAnswer: .seconds(2)) == nil)
        // The Mac slept for an hour: neither the watchdog nor the main thread ran.
        #expect(stall.tick(now: .seconds(3602), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(3604), lastAnswer: .seconds(3603)) == nil)
        // A stall after the wake counts from the wake, not from before the sleep.
        #expect(stall.tick(now: .seconds(3606), lastAnswer: .seconds(3603)) == nil)
        #expect(stall.tick(now: .seconds(3609), lastAnswer: .seconds(3603)) == .stalled(for: .seconds(6)))
    }

    /// Worth: a stall that began just before a sleep reported as recovered (or never reported again) after the wake.
    @Test func aSuspensionDuringAStallStartsOver() {
        var stall = detector()
        #expect(stall.tick(now: .seconds(2), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(8), lastAnswer: .seconds(2)) == .stalled(for: .seconds(6)))
        #expect(stall.tick(now: .seconds(100), lastAnswer: .seconds(2)) == nil)
        #expect(stall.tick(now: .seconds(106), lastAnswer: .seconds(2)) == .stalled(for: .seconds(6)))
    }
}
