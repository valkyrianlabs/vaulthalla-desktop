/// How much the realm spends, by what the GPU at hand really took. It starts with everything; a GPU that doesn't keep up
/// loses the dearest things first, never a node, a word or a link.
struct FlowQuality: Sendable, Equatable {
    enum Level: Int, Sendable, CaseIterable, Comparable {
        case everything
        /// No more than 60 frames a second.
        case sixty
        /// Without the floor's reflection, and with less dust in the streams.
        case plain
        /// Fewer pixels too.
        case spare

        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
        var hasMirror: Bool { self < .plain }
        /// The part of a stream's fine particles that is drawn. The comets, which are what a rate is read by, all stay.
        var dust: Double { self < .plain ? 1 : 0.35 }
        var scale: Double { self < .spare ? 1 : 0.75 }
        func framesPerSecond(_ wanted: Int) -> Int { self < .sixty ? wanted : min(wanted, 60) }
    }

    private(set) var level = Level.everything
    private var average = 0.0, over = 0, under = 0.0
    /// What was tried and didn't hold isn't tried again.
    private var ceiling = Level.everything
    private var sinceRaised = Double.infinity

    /// The part of a frame's time the GPU may take: the rest is the window server's and the other apps'.
    static let share = 0.55
    /// So many frames over the budget in a row, and so many seconds well under it.
    static let patience = 24, calm = 8.0

    /// One frame took `seconds` on the GPU, at `rate` frames a second. True when the level changed.
    mutating func drew(in seconds: Double, rate: Int) -> Bool {
        guard seconds.isFinite, seconds > 0, rate > 0 else { return false }
        average = average == 0 ? seconds : average + (seconds - average) * 0.12
        let frame = 1 / Double(rate), budget = frame * Self.share
        sinceRaised += frame
        over = average > budget ? over + 1 : 0
        under = average < budget * 0.3 ? under + frame : 0
        if over >= Self.patience, let next = Level(rawValue: level.rawValue + 1) {
            if sinceRaised < 30 { ceiling = next }
            set(next)
            return true
        }
        if under >= Self.calm, level > ceiling, let next = Level(rawValue: level.rawValue - 1) {
            set(next)
            sinceRaised = 0
            return true
        }
        return false
    }

    private mutating func set(_ next: Level) { (level, average, over, under) = (next, 0, 0, 0) }
}

/// What a person asked macOS for, as far as the realm can give it.
package struct FlowLook: Sendable, Hashable {
    /// Lines, names and what stands back are brighter, and less lies between them.
    package var increasesContrast = false
    /// No mist, no reflection, no haze round the lights.
    package var reducesTransparency = false

    package init(increasesContrast: Bool = false, reducesTransparency: Bool = false) {
        self.increasesContrast = increasesContrast
        self.reducesTransparency = reducesTransparency
    }

    var mist: Double { reducesTransparency ? 0 : increasesContrast ? 0.35 : 1 }
    var haze: Double { reducesTransparency ? 0.25 : increasesContrast ? 0.6 : 1 }
    var lines: Double { increasesContrast ? 1.9 : reducesTransparency ? 1.25 : 1 }
    var hasMirror: Bool { !reducesTransparency && !increasesContrast }
    /// How lit what stands back still is.
    var dimmest: Double { increasesContrast ? 0.45 : 0.15 }
}
