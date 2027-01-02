import Foundation
import Testing
@testable import VHNodes

@Suite struct CrosshairTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }
    private var window: ClosedRange<Date> { at(0)...at(1440) }

    private func trend(_ key: String, _ minutes: [Double]) -> HealthTrend {
        HealthTrend(key: key, label: key, unit: "count", points: minutes.map { .init(date: at($0), value: $0) })
    }

    /// Worth: a crosshair between two samples reading a value nobody recorded there.
    @Test func thePointerRestsOnASample() {
        let line = trend("line", [0, 10, 20, 30])
        #expect(line.sample(at: at(13), in: window) == at(10))
        #expect(line.sample(at: at(16), in: window) == at(20))
        #expect(HealthTrend.sample(at: at(16), of: [line, trend("other", [5, 15, 25])], in: window) == at(15))
        #expect(HealthTrend.sample(at: at(16), of: [], in: window) == nil)
    }

    /// Worth: a gap in the record hidden by a crosshair that jumps over it.
    @Test func inAGapThereIsNothingToRestOn() {
        let line = trend("line", [0, 10, 20, 30, 300, 310, 320])
        #expect(line.sample(at: at(150), in: window) == nil)
        #expect(line.sample(at: at(304), in: window) == at(300))
    }

    @Test func overBarsItRestsInTheirMiddle() {
        let bars = trend("operations_failed", [30, 90])
        #expect(bars.sample(at: at(10), in: window) == at(30))
        #expect(bars.sample(at: at(119), in: window) == at(90))
        #expect(bars.sample(at: at(700), in: window) == nil)
    }

    /// Worth: a trackpad that hums over a month of samples, or one that answers a pointer that only comes in.
    @Test func theTrackpadAnswersEachSampleAndNeverHums() {
        var detents = SampleDetents()
        var felt: [Bool] = []
        for (sample, ms) in [(0.0, 0), (0, 10), (10, 100), (20, 120), (30, 140), (40, 160)] { felt.append(detents.move(to: at(sample), now: .milliseconds(ms))) }
        #expect(felt == [false, false, true, false, false, true])
        let left = detents.move(to: nil, now: .seconds(1))
        let back = detents.move(to: at(10), now: .seconds(2))
        let again = detents.move(to: at(20), now: .seconds(3))
        #expect((left, back, again) == (false, false, true))
    }
}
