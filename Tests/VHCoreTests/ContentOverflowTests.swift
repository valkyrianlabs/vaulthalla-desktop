import CoreGraphics
import Testing
import VHCore

@Suite struct ContentOverflowTests {
    private let window = CGSize(width: 1600, height: 1000)

    /// Worth: the blank window of issue #156 going unlogged again, or the same overflow logged on every layout pass.
    @Test func reportsEachOverflowOnceUntilTheContentFitsAgain() {
        var detector = ContentOverflowDetector()
        #expect(detector.measure(content: window, window: window) == nil)
        let tall = CGSize(width: 1600, height: 2488)
        #expect(detector.measure(content: tall, window: window) == .init(content: tall, window: window))
        // Still too tall, the window resized: the same occurrence.
        #expect(detector.measure(content: tall, window: CGSize(width: 1573, height: 1016)) == nil)
        #expect(detector.measure(content: CGSize(width: 1600, height: 2397), window: window) == nil)
        // It fits again (another page), then overflows again: a second occurrence.
        #expect(detector.measure(content: window, window: window) == nil)
        #expect(detector.measure(content: tall, window: window) == .init(content: tall, window: window))
    }

    @Test func widerContentIsAnOverflowToo() {
        var detector = ContentOverflowDetector()
        let wide = CGSize(width: 1700, height: 1000)
        #expect(detector.measure(content: wide, window: window) == .init(content: wide, window: window))
    }

    /// Worth: false alarms from fractional points, or from a view measured before it is in a window.
    @Test func roundingAndAMissingWindowAreNotOverflows() {
        var detector = ContentOverflowDetector()
        #expect(detector.measure(content: CGSize(width: 1600.5, height: 1000.5), window: window) == nil)
        #expect(detector.measure(content: CGSize(width: 1600, height: 2488), window: .zero) == nil)
        #expect(detector.measure(content: CGSize(width: 980, height: 640), window: CGSize(width: 980, height: 640)) == nil)
    }
}
