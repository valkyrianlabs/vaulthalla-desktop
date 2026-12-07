public import Foundation

/// A node's transfer slots: at most ``limit`` transfers run at once, started in the order they were queued.
///
/// An upload waiting for its external drive gives its slot up meanwhile, so other uploads and downloads go on. Once
/// the drive is back it queues for a slot again in its original place, ahead of transfers queued after it, and
/// resumes from what the node acknowledged.
@MainActor
public final class TransferSlots {
    public enum Phase: Equatable, Sendable {
        /// Waiting for a slot (to start, or to resume after its drive came back).
        case queued
        case running
        /// Waiting for its drive, holding no slot.
        case waitingForDrive(UploadSourceVolume)
    }

    public let limit: Int
    /// Starts a queued transfer that got a slot.
    private let start: (UUID) -> Void
    /// Every change of phase, for the Transfers panel.
    private let changed: (UUID, Phase) -> Void
    /// Arrival order, kept while a transfer may run again (``forget(_:)`` drops it).
    private var order: [UUID] = []
    private var phases: [UUID: Phase] = [:]
    /// Uploads whose drive came back, each waiting for a slot to resume in.
    private var resumes: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init(limit: Int, start: @escaping (UUID) -> Void, changed: @escaping (UUID, Phase) -> Void = { _, _ in }) {
        self.limit = limit
        self.start = start
        self.changed = changed
    }

    public func phase(_ id: UUID) -> Phase? { phases[id] }

    public var running: Int { phases.values.count { $0 == .running } }

    /// Queues `id`; a transfer queued again (Retry) keeps its original place.
    public func enqueue(_ id: UUID) {
        if !order.contains(id) { order.append(id) }
        set(id, .queued)
        pump()
    }

    /// `id` ended (done, failed or cancelled): its slot goes to the next in line.
    public func finished(_ id: UUID) {
        phases[id] = nil
        resumes.removeValue(forKey: id)?.resume()
        pump()
    }

    /// `id` can't run again.
    public func forget(_ id: UUID) {
        finished(id)
        order.removeAll { $0 == id }
    }

    /// For a running upload's ``UploadControl``: frees its slot while `volume` is away, waits with `until` for the
    /// drive, then waits in line for a slot. Returns at once when the task is cancelled, which the upload then handles
    /// as a cancel.
    public func waitForDrive(_ id: UUID, _ volume: UploadSourceVolume,
                             until: @Sendable (UploadSourceVolume) async -> Void) async {
        guard phases[id] == .running else { return await until(volume) }
        set(id, .waitingForDrive(volume))
        pump()
        await until(volume)
        guard !Task.isCancelled, phases[id] == .waitingForDrive(volume) else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume() }
                resumes[id] = continuation
                set(id, .queued)
                pump()
            }
        } onCancel: {
            Task { @MainActor in self.abandonWait(id, volume) }
        }
    }

    /// A cancelled upload stops waiting for a slot; it ends without taking one.
    private func abandonWait(_ id: UUID, _ volume: UploadSourceVolume) {
        guard let continuation = resumes.removeValue(forKey: id) else { return }
        set(id, .waitingForDrive(volume))
        continuation.resume()
    }

    private func pump() {
        var free = limit - running
        for id in order where free > 0 && phases[id] == .queued {
            free -= 1
            set(id, .running)
            if let resume = resumes.removeValue(forKey: id) {
                resume.resume()
            } else {
                start(id)
            }
        }
    }

    private func set(_ id: UUID, _ phase: Phase) {
        phases[id] = phase
        changed(id, phase)
    }
}
