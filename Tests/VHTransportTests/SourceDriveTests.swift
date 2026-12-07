import Foundation
import Testing
@testable import VHTransport

/// Uploads from an external drive that goes away: what a failed read means (``ResumableUploader/verdict``), and the
/// node's transfer slots while uploads wait for their drive (``TransferSlots``). The drive is an in-memory fake.
@Suite struct SourceDriveTests {
    static let photos = URL(filePath: "/Volumes/Photos")
    static let file = SourceIdentity(size: 8 << 20, modifiedSeconds: 2200, modifiedNanoseconds: 1, inode: 12, device: 4)
    static let volume = UploadSourceVolume(uuid: "photos", relativePath: "trip/a.mov", name: "Photos")
    static let source = photos.appending(path: "trip/a.mov")

    /// A drive as the uploader sees it: where it is mounted (nil: not mounted), what `stat` answers for its files,
    /// and whether its device still answers.
    struct FakeDrive: SourceVolumeProbe {
        var root: URL? = SourceDriveTests.photos
        var files: [String: Result<SourceIdentity, POSIXError>] = [
            SourceDriveTests.source.path: .success(SourceDriveTests.file),
        ]
        var present = true

        func locate(_ volume: UploadSourceVolume, from source: URL?) -> URL? {
            guard let root else { return nil }
            if let source, source.path.hasPrefix(root.path + "/") { return source }
            return UploadSourceVolume.path(volume.relativePath, on: root)
        }

        func identity(of url: URL) -> Result<SourceIdentity, POSIXError> { files[url.path] ?? .failure(POSIXError(.ENOENT)) }

        func isPresent(_ volume: UploadSourceVolume) -> Bool { root != nil && present }
    }

    func verdict(_ drive: FakeDrive) -> ResumableUploader.SourceVerdict {
        ResumableUploader.verdict(source: Self.source, identity: Self.file, volume: Self.volume, probe: drive)
    }

    /// Worth: a drive pulled mid-part is still listed for a moment while its file stops answering; the upload must
    /// pause for the drive (and its hook must not call the drive back yet) instead of failing the file or starting
    /// it over, though the person was told reconnecting resumes it.
    @Test func aDyingMountWaitsForTheDrive() {
        var dying = FakeDrive()
        dying.files[Self.source.path] = .failure(POSIXError(.EIO))
        #expect(verdict(dying) == .waitForDrive)
        #expect(!Self.volume.isReachable(probe: dying))
        dying.present = false
        dying.files[Self.source.path] = .failure(POSIXError(.ENOENT))
        #expect(verdict(dying) == .waitForDrive)
        // stat still answers from the cache, but the device is gone.
        dying.files[Self.source.path] = .success(Self.file)
        #expect(verdict(dying) == .waitForDrive)
        dying.root = nil
        #expect(verdict(dying) == .waitForDrive)
        #expect(!Self.volume.isReachable(probe: dying))
        // Back on another mount point with the same file: resume from the node's ranges there.
        var back = FakeDrive(root: URL(filePath: "/Volumes/Photos 1"))
        back.files = [URL(filePath: "/Volumes/Photos 1/trip/a.mov").path: .success(Self.file)]
        #expect(Self.volume.isReachable(probe: back))
        #expect(verdict(back) == .waitForDrive)
    }

    /// Worth: a file edited or replaced on a drive that is still there must be refused as changed, not waited for
    /// (it would wait forever) or resumed (the node would assemble two different files).
    @Test func aChangedFileIsRefused() {
        for change in [\SourceIdentity.size, \.modifiedSeconds] as [WritableKeyPath<SourceIdentity, Int64>] {
            var drive = FakeDrive()
            var edited = Self.file
            edited[keyPath: change] += 1
            drive.files[Self.source.path] = .success(edited)
            #expect(verdict(drive) == .changed)
        }
        var replaced = FakeDrive()
        var other = Self.file
        other.inode += 1
        replaced.files[Self.source.path] = .success(other)
        #expect(verdict(replaced) == .changed)
        var removed = FakeDrive()
        removed.files = [:]
        #expect(verdict(removed) == .changed)
    }

    /// Worth: a real read error on a drive that is mounted and answers must fail the file with its reason, not
    /// leave it waiting for a drive that is already there.
    @Test func anIOErrorOnAReadableDriveFails() {
        #expect(verdict(FakeDrive()) == .failed)
    }

    /// Worth: three uploads waiting for an unplugged drive (or restored at launch while it is away) must not hold
    /// every slot of the node; once the drive is back, the waiting upload takes the next free slot ahead of
    /// transfers queued after it.
    @MainActor @Test func uploadsWaitingForTheirDriveHoldNoSlot() async {
        let settle = Settle()
        let gate = DriveGate(settle)
        var started: [UUID] = []
        let slots = TransferSlots(limit: 3) { started.append($0) } changed: { _, _ in settle.poke() }
        let ids = (0..<7).map { _ in UUID() }
        let volumes = (0..<3).map { UploadSourceVolume(uuid: "drive-\($0)", relativePath: "a.mov") }
        for id in ids[0..<3] { slots.enqueue(id) }
        #expect(started == Array(ids[0..<3]))
        let waits = (0..<3).map { index in
            Task { await slots.waitForDrive(ids[index], volumes[index], until: { await gate.wait($0) }) }
        }
        #expect(await settle.until { gate.waiting == 3 })
        #expect(slots.running == 0)
        #expect(slots.phase(ids[0]) == .waitingForDrive(volumes[0]))

        // A fourth transfer (and two more) start at once.
        for id in ids[3..<6] { slots.enqueue(id) }
        #expect(started == Array(ids[0..<6]))

        // The first drive returns while every slot is busy: the upload queues, ahead of one queued after it.
        gate.reconnect(volumes[0])
        #expect(await settle.until { slots.phase(ids[0]) == .queued })
        slots.enqueue(ids[6])
        slots.finished(ids[3])
        await waits[0].value
        #expect(slots.phase(ids[0]) == .running)
        #expect(slots.phase(ids[6]) == .queued)
        slots.finished(ids[4])
        #expect(started.last == ids[6])

        for index in 1..<3 { gate.reconnect(volumes[index]) }
        for id in [ids[0], ids[5], ids[6]] { slots.finished(id) }
        for wait in waits { await wait.value }
        #expect(slots.running == 2)
    }
}

/// Lets a test wait for a condition, re-checked whenever something changed; false after a failsafe, so a slot that
/// never frees fails the test instead of hanging it.
@MainActor final class Settle {
    private var waiters: [(id: UUID, ready: () -> Bool, continuation: CheckedContinuation<Bool, Never>)] = []

    func poke() {
        for waiter in waiters where waiter.ready() {
            waiters.removeAll { $0.id == waiter.id }
            waiter.continuation.resume(returning: true)
        }
    }

    func until(_ ready: @escaping () -> Bool) async -> Bool {
        if ready() { return true }
        return await withCheckedContinuation { continuation in
            let id = UUID()
            waiters.append((id, ready, continuation))
            Task {
                try? await Task.sleep(for: .seconds(5))
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
                waiters.remove(at: index).continuation.resume(returning: false)
            }
        }
    }
}

/// External drives an upload waits for, reconnected by the test.
@MainActor final class DriveGate {
    private let settle: Settle
    private var back: Set<String> = []
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]

    init(_ settle: Settle) { self.settle = settle }

    var waiting: Int { waiters.count }

    func wait(_ volume: UploadSourceVolume) async {
        guard !back.contains(volume.uuid) else { return }
        await withCheckedContinuation { continuation in
            waiters[volume.uuid] = continuation
            settle.poke()
        }
    }

    func reconnect(_ volume: UploadSourceVolume) {
        back.insert(volume.uuid)
        waiters.removeValue(forKey: volume.uuid)?.resume()
    }
}
