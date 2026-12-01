import Foundation

/// The few pasteboard calls a concealed copy needs; the app implements them over `NSPasteboard.general`.
@MainActor
public protocol ConcealedPasteboard: AnyObject {
    /// The pasteboard's change count now.
    var changeCount: Int { get }
    /// Replaces the contents with `text`, marked ``ConcealedClipboard/concealedType``, and returns the change count
    /// after the write.
    func writeConcealed(_ text: String) -> Int
    /// Empties the pasteboard.
    func clear()
}

/// Copies lockbox values only: each copy is marked concealed (clipboard managers that honour
/// `org.nspasteboard.ConcealedType` don't record it) and the pasteboard is emptied after ``clearAfter``, unless
/// something else was copied in the meantime. A newer copy restarts the clock.
@MainActor
public final class ConcealedClipboard {
    /// The marker type clipboard managers read (nspasteboard.org).
    public static let concealedType = "org.nspasteboard.ConcealedType"
    public static let clearAfter: Duration = .seconds(90)

    private let pasteboard: any ConcealedPasteboard
    private let delay: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var pending: Task<Void, Never>?
    /// The change count right after our last write.
    private(set) var written: Int?

    public init(pasteboard: any ConcealedPasteboard, clearAfter: Duration = ConcealedClipboard.clearAfter,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.pasteboard = pasteboard
        delay = clearAfter
        self.sleep = sleep
    }

    /// Whether the clear may run: nothing else wrote to the pasteboard since our copy.
    public nonisolated static func shouldClear(written: Int?, current: Int) -> Bool {
        guard let written else { return false }
        return written == current
    }

    /// Copies `text` concealed and schedules the clear. Returns the scheduled clear (tests await it).
    @discardableResult
    public func copy(_ text: String) -> Task<Void, Never> {
        pending?.cancel()
        let count = pasteboard.writeConcealed(text)
        written = count
        let task = Task { [weak self, delay, sleep] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.clearIfUnchanged(expected: count)
        }
        pending = task
        return task
    }

    private func clearIfUnchanged(expected: Int) {
        guard written == expected, Self.shouldClear(written: written, current: pasteboard.changeCount) else { return }
        pasteboard.clear()
        written = nil
    }
}
