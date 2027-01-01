/// Bytes per second from a counter that somebody else keeps: the transfers Finder makes for a vault run in the File Provider
/// extension, and all the app is given is how many bytes of them are through (`NSFileProviderManager.globalProgress(for:)`).
///
/// The counter starts over whenever macOS finishes everything it had under way, so one that falls is a new beginning, not
/// movement. Without news for ``patience`` nothing moves.
public struct RateMeter: Sendable, Equatable {
    /// The rate is the mean over this many seconds.
    public static let span = 6.0
    public static let patience = 4.0

    private var seen: [Sample] = []
    private struct Sample: Sendable, Equatable { var at: Double, bytes: Int64 }

    public init() {}

    /// The counter as it stands at `time`, in seconds. nil: nothing is under way.
    public mutating func take(_ bytes: Int64?, at time: Double) -> Double? {
        guard let bytes, bytes >= 0 else { seen = []; return nil }
        if let last = seen.last, bytes < last.bytes { seen = [] }
        // The first look at a transfer isn't its beginning: only what comes after it is measured.
        if seen.last?.bytes != bytes || seen.count < 2 { seen.append(Sample(at: time, bytes: bytes)) }
        while seen.count > 2, time - seen[1].at > Self.span { seen.removeFirst() }
        guard let first = seen.first, let last = seen.last, last.bytes > first.bytes, time - last.at < Self.patience else {
            // At rest: a transfer that begins later isn't spread over the pause before it.
            if let last = seen.last, time - last.at >= Self.patience { seen = [Sample(at: time, bytes: last.bytes)] }
            return nil
        }
        return Double(last.bytes - first.bytes) / max(time - first.at, 1)
    }
}
