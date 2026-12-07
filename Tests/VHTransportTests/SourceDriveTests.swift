import Foundation
import Testing
@testable import VHTransport

/// Uploads from an external drive that goes away: what a failed read means (``ResumableUploader/verdict``). The drive
/// is an in-memory fake.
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
}
