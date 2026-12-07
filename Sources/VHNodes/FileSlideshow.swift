/// The gallery's slideshow: the open folder's pictures one after another on the stage, in the gallery's order, as Quick
/// Look plays a selection. It loops back to the first picture after the last, as Quick Look does, and pauses whenever
/// the person moves on their own (a click in the strip, an arrow key, type-to-select) or the window loses focus.
///
/// A plain value on an injected clock: the app wakes it at ``remaining`` and calls ``tick()``; tests move a manual
/// clock instead of waiting. Works on item ids, so it never depends on how the gallery draws them.
public struct FileSlideshow: Sendable {
    /// The intervals offered, shortest first.
    public static let intervals: [Duration] = [.seconds(2), .seconds(3), .seconds(5), .seconds(10)]
    /// Until the person picks another: three seconds, about Quick Look's pace.
    public static let standardInterval: Duration = .seconds(3)

    /// Whether `item` takes part: a file the node renders as a still (a photo, a RAW photo's preview, a PDF's first
    /// page). Folders, files without a render and videos are skipped: a video never autoplays, so a slideshow would only
    /// show its poster.
    public static func shows(_ item: FileItem) -> Bool {
        !item.isDirectory && item.hasThumbnail && !item.isVideo
    }

    /// An interval from the list, or the standard one (a stored value written by hand, an older list).
    public static func offered(_ interval: Duration) -> Duration {
        intervals.contains(interval) ? interval : standardInterval
    }

    /// The pictures, in the gallery's order.
    public private(set) var slides: [String] = []
    /// Whether it advances by itself.
    public private(set) var isPlaying = false
    public private(set) var interval: Duration
    /// The current picture's place in ``slides``. When the stage shows something else (a folder the person clicked),
    /// the picture the slideshow goes on from: the first one after it.
    private var index: Int?
    /// The gallery's whole order, for finding where a non-picture sits.
    private var order: [String] = []
    /// Each picture's place in ``slides`` (folders hold tens of thousands of entries: no linear searches).
    private var places: [String: Int] = [:]
    /// What the gallery's stage shows.
    private var shown: String?
    /// When the next picture is due, in ``time``.
    private var due: Duration?
    private let time: ClockTime

    public init<C: Clock>(interval: Duration = standardInterval, clock: C) where C.Duration == Duration {
        self.interval = Self.offered(interval)
        time = ClockTime(clock)
    }

    /// The picture the slideshow is on.
    public var current: String? { index.map { slides[$0] } }

    /// Whether playing would show anything new: two pictures or more.
    public var canPlay: Bool { slides.count > 1 }

    /// Time until the next picture is due; nil while paused.
    public var remaining: Duration? {
        guard isPlaying, let due else { return nil }
        return max(.zero, due - time.now())
    }

    /// "3 of 12": the current picture's place, when the stage shows it.
    public var position: (number: Int, of: Int)? {
        guard let index, shown == slides[index] else { return nil }
        return (index + 1, slides.count)
    }

    /// The renders to ask for: the current picture, then the next and the previous one in the slideshow's order (which
    /// skips what isn't a picture), never further.
    public var neighbours: [String] {
        guard let index else { return [] }
        let count = slides.count
        var wanted = [slides[index]]
        for offset in [1, -1] {
            let id = slides[(index + offset + count) % count]
            if !wanted.contains(id) { wanted.append(id) }
        }
        return wanted
    }

    /// The folder's items in the gallery's order, and which of them are pictures. Keeps the current picture when it is
    /// still listed; pauses when no picture is left.
    public mutating func update(order: [String], isSlide: (String) -> Bool, shown: String?) {
        let current = current
        self.order = order
        slides = order.filter(isSlide)
        places = Dictionary(slides.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        self.shown = shown
        if let current, let kept = places[current], shown == nil || shown == current {
            index = kept
        } else {
            index = anchor(for: shown)
        }
        if !canPlay { pause() }
    }

    /// The gallery's stage moved to `id`. Anything but the slideshow's own advance is the person navigating: pause,
    /// and go on from there later.
    public mutating func show(_ id: String?) {
        guard id != shown else { return }
        shown = id
        guard id != current else { return }
        pause()
        index = anchor(for: id)
    }

    /// Starts playing. Returns the picture to show at once when the stage isn't on one (a folder is selected), else
    /// nil: the current picture stays for a full interval.
    public mutating func play() -> String? {
        guard canPlay, let current else { return nil }
        isPlaying = true
        due = time.now() + interval
        guard shown != current else { return nil }
        shown = current
        return current
    }

    public mutating func pause() {
        isPlaying = false
        due = nil
    }

    /// Play or pause; returns what ``play()`` returns.
    public mutating func toggle() -> String? {
        if isPlaying {
            pause()
            return nil
        }
        return play()
    }

    /// A new interval, counted from now when playing.
    public mutating func setInterval(_ interval: Duration) {
        self.interval = Self.offered(interval)
        if isPlaying { due = time.now() + self.interval }
    }

    /// The next picture when it is due (after the last, the first again), else nil. A late wake-up moves one picture,
    /// never several, and the next interval counts from now.
    public mutating func tick() -> String? {
        guard isPlaying, let due, let index, time.now() >= due else { return nil }
        let next = (index + 1) % slides.count
        self.index = next
        shown = slides[next]
        self.due = time.now() + interval
        return slides[next]
    }

    /// The previous (-1) or next (+1) picture by hand, wrapping around like the slideshow: pauses, and returns the
    /// picture to show.
    public mutating func step(_ delta: Int) -> String? {
        guard let index, !slides.isEmpty, delta != 0 else { return nil }
        pause()
        // On a non-picture the anchor is already the next picture: forward counts it as the first step.
        let onSlide = shown == slides[index]
        let target = !onSlide && delta > 0 ? index + delta - 1 : index + delta
        let count = slides.count
        let next = ((target % count) + count) % count
        self.index = next
        shown = slides[next]
        return slides[next]
    }

    /// Where the slideshow goes on from when the stage shows `id`: that picture, else the first picture after it in
    /// the gallery's order (wrapping), else the first picture.
    private func anchor(for id: String?) -> Int? {
        guard !slides.isEmpty else { return nil }
        if let id, let exact = places[id] { return exact }
        guard let id, let place = order.firstIndex(of: id) else { return 0 }
        return order[(place + 1)...].lazy.compactMap { places[$0] }.first ?? 0
    }
}
