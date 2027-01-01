/// Whether a view animates, and how fast. Kept apart from the views so every rule is tested.
public struct FlowPlayback: Sendable, Hashable {
    /// What the Mac and the window say now.
    public struct Conditions: Sendable, Hashable {
        public var isWindowActive = true
        public var isVisible = true
        public var reduceMotion = false
        public var lowPowerMode = false
        public var onBattery = false
        /// The thermal state is serious or critical.
        public var isHot = false
        public var maximumFramesPerSecond = 60

        public init() {}
    }

    public enum Mode: Sendable, Hashable {
        /// Frames keep coming, at most this many a second.
        case playing(framesPerSecond: Int)
        /// No frames. While the window can still be seen, new figures are drawn once, at rest.
        case paused
        /// One composed frame, drawn again only when the figures change.
        case still
    }

    /// `isMoving`: something travels or a change is still easing. Without it only the slow drift remains, which needs
    /// half the frames.
    public static func mode(_ c: Conditions, isMoving: Bool) -> Mode {
        if !c.isVisible { return .paused }
        if c.reduceMotion || c.lowPowerMode || c.isHot { return .still }
        if !c.isWindowActive { return .paused }
        guard isMoving else { return .playing(framesPerSecond: 30) }
        return .playing(framesPerSecond: c.onBattery ? min(60, c.maximumFramesPerSecond) : min(120, c.maximumFramesPerSecond))
    }
}
