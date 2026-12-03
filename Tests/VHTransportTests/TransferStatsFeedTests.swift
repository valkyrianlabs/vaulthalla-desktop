import Foundation
import Synchronization
import Testing
import VHCore
@testable import VHTransport

/// The feed's re-read waits, given by the test one at a time (``TransferStatsFeed``'s `settle` in the app).
final class Ticker: Sendable {
    private let state = Mutex<(ticks: Int, waiter: CheckedContinuation<Void, Never>?)>((0, nil))

    func tick() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.ticks += 1
            return nil
        }
        waiter?.resume()
    }

    /// Returns at the next tick (or one given before), or once the task is cancelled.
    func pause() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = state.withLock { state -> Bool in
                    if Task.isCancelled { return true }
                    if state.ticks > 0 {
                        state.ticks -= 1
                        return true
                    }
                    state.waiter = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            state.withLock { state in defer { state.waiter = nil }; return state.waiter }?.resume()
        }
    }
}

/// ``TransferStatsFeed``: a node's monitor as the connection view's ``TransferStats``, nil once idle.
@Suite struct TransferStatsFeedTests {
    /// Worth: catches the status view showing nothing while parts move, keeping stale numbers once transfers are
    /// idle (the meter drains with no new event, so only the feed's own re-read can clear it), or a node not cleared
    /// on stop. The monitor's clock and the re-read are the test's; reports are handed over as they come.
    @Test func reportsWhileTransfersMoveAndNilOnceIdle() async throws {
        let now = Mutex<Double>(100)
        let monitor = TransferMonitor(node: "n1", clock: { now.withLock { $0 } })
        let board = TransferStatsBoard()
        let node = NodeID(rawValue: "n1")
        let ticker = Ticker()

        // Idle at first: the view shows nothing reported.
        let atFirst = board.updates()
        let feed = TransferStatsFeed(monitor: monitor, node: node, board: board, pause: { await ticker.pause() })
        let initial = try #require(await first(atFirst) { _ in true })
        #expect(initial.0 == node && initial.1 == nil)

        // A part starts: the snapshot as stats, with the tuner's numbers.
        let moving = board.updates()
        _ = monitor.partStarted(bytes: 1 << 20)
        let startedReport = try #require(await first(moving) { $0.1 != nil })
        let started = try #require(startedReport.1)
        #expect(started.partsInFlight == 1 && started.partBytes == 64 << 20 && started.concurrency == 2)
        #expect(started.tuning == true && started.serverBound == false && started.source == .defaults)

        // It ends having moved bytes: still active while the rate meter holds them.
        let ending = board.updates()
        monitor.uploaded(1 << 20)
        monitor.partEnded(bytes: 1 << 20)
        let ended = try #require(await first(ending) { $0.1?.partsInFlight == 0 })
        #expect((ended.1?.throughputUp ?? 0) > 0)

        // Nothing moves for longer than the meter's window: the feed's own re-read reports idle (nil).
        let draining = board.updates()
        now.withLock { $0 += 10 }
        ticker.tick()
        #expect(await first(draining) { $0.1 == nil } != nil)
        #expect(board.stats(for: node) == nil)

        // Stopping clears the node too.
        board.report(TransferStats(throughputUp: 1), for: node)
        feed.stop()
        #expect(board.stats(for: node) == nil)
    }

    @Test func mapsEveryEstimateSource() {
        for source in [TransferTuner.Estimate.Source.defaults, .cached, .calibrated, .measured] {
            var snapshot = TransferTuningSnapshot.idle
            snapshot.source = source
            #expect(TransferStats(snapshot).source?.rawValue == source.rawValue)
        }
    }
}
