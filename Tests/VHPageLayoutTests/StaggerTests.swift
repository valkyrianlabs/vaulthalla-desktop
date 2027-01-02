import Testing
@testable import VHPageLayout

@Suite struct StaggerTests {
    /// Worth: a long strip whose last mark comes seconds late, or marks that come in a heap.
    @Test func marksFollowWithinTheirBounds() {
        #expect(Stagger.delay(at: 0, of: 1) == 0)
        #expect(Stagger.delay(at: 0, of: 5) == 0)
        #expect(abs(Stagger.delay(at: 1, of: 3) - 0.070) < 1e-9)
        #expect(abs(Stagger.delay(at: 29, of: 30) - 0.62) < 1e-9)
        #expect(abs(Stagger.delay(at: 1, of: 500) - 0.009) < 1e-9)
        #expect(Stagger.delay(at: 9, of: 3) == Stagger.delay(at: 2, of: 3))
    }
}
