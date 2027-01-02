import SwiftUI

/// A mark on a time axis that comes in once, after the ones before it (M11). Where nothing travels (``Motion/isStill``) it is there.
private struct PopsIn: ViewModifier {
    var delay: Double
    var anchor: UnitPoint

    @State private var isThere = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isThere ? 1 : 0.2, anchor: anchor)
            .opacity(isThere ? 1 : 0)
            .onAppear {
                guard !isThere else { return }
                withAnimation(Motion.travel(.base, .snap)?.delay(delay)) { isThere = true }
            }
    }
}

extension View {
    /// `position` of `count` along the axis, the earliest first. `isArriving`: with the others; what joins them later doesn't wait.
    func popsIn(at position: Int, of count: Int, isArriving: Bool, anchor: UnitPoint = .bottom) -> some View {
        modifier(PopsIn(delay: isArriving ? Stagger.delay(at: position, of: count) : 0, anchor: anchor))
    }
}
