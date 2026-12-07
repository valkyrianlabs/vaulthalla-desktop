public import CoreGraphics

/// Whether a window's content is laid out bigger than the window's content area (issue #156: a node's Devices page
/// laid the window's content out 2488 pt tall in a 1000 pt window, centered, so the window showed an empty slice of it
/// and looked blank, with nothing in the log).
///
/// Fed every size change of the content or the window, it reports an overflow once, at the first measurement where the
/// content is taller or wider than the window by more than ``tolerance``, and then stays quiet until the content fits
/// again: one log line per occurrence, never one per frame. A window size of zero (the view isn't in a window yet)
/// is no measurement.
public struct ContentOverflowDetector: Sendable, Equatable {
    public struct Overflow: Sendable, Equatable {
        public var content: CGSize
        public var window: CGSize

        public init(content: CGSize, window: CGSize) {
            self.content = content
            self.window = window
        }
    }

    /// Rounding between the two measurements (backing scale, fractional points) is not an overflow.
    public static let tolerance: CGFloat = 1

    private var overflowing = false

    public init() {}

    /// The content and the window's content area as just laid out. Returns the overflow when one begins.
    public mutating func measure(content: CGSize, window: CGSize) -> Overflow? {
        guard window.width > 0, window.height > 0 else { return nil }
        let overflows = content.height > window.height + Self.tolerance || content.width > window.width + Self.tolerance
        defer { overflowing = overflows }
        return overflows && !overflowing ? Overflow(content: content, window: window) : nil
    }
}
