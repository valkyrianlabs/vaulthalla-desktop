import Foundation
import Testing
@testable import VHTransport

/// The resumable uploader's own arithmetic (the server's transfer-protocol.md §3): error codes, stored-range
/// bookkeeping, part carving within the node's limits, and the headers it reads and writes. The session exchange
/// itself runs against a real daemon in the live suite (design/interop-testing.md).
///
/// Worth: catches parts carved past the node's limits, stored ranges miscounted (bytes sent twice or never), and
/// error codes or headers misread.
@Suite struct ResumableUploadTests {
    static let mib = 1 << 20

    @Test func errorCodesMapWithoutReadingWords() {
        func body(_ code: String) -> Data { Data(#"{"error":{"code":"\#(code)","message":"already exists"}}"#.utf8) }
        #expect(TransferError.coded(status: 409, body: body("part_overlap")) == .status(409, "already exists"))
        #expect(TransferError.coded(status: 412, body: body("precondition_failed"), etag: "\"e\"")
                == .preconditionFailed(currentVersion: "\"e\""))
        #expect(TransferError.coded(status: 413, body: body("file_too_large")) == .fileTooLarge)
        #expect(TransferError.coded(status: 507, body: body("insufficient_storage")) == .quotaExceeded)
        #expect(TransferError.coded(status: 429, body: body("too_many_parts_in_flight")) == .busy)
        #expect(TransferError.coded(status: 404, body: body("not_found")) == .uploadExpired)
        #expect(TransferError.coded(status: 403, body: Data()) == .forbidden)
        #expect(TransferError.coded(status: nil, code: "key_rotated", message: nil) == .keyRotated)
        #expect(TransferError.coded(status: nil, code: "quota_exceeded", message: nil) == .quotaExceeded)
        #expect(TransferError.keyRotated.message.contains("key changed"))
    }

    @Test func byteRangesCoalesceAndFindGaps() {
        var ranges = ByteRanges(wire: [[10, 20], [0, 5], [5, 8], [30, 40]])
        #expect(ranges.wire == [[0, 8], [10, 20], [30, 40]])
        #expect(ranges.gaps(upTo: 50) == [8..<10, 20..<30, 40..<50])
        ranges.insert(8..<30)
        #expect(ranges.wire == [[0, 40]])
        #expect(ranges.byteCount == 40)
        #expect(ranges.contains(3..<39) && !ranges.contains(39..<41))
        #expect(ByteRanges(wire: [[5, 5], [9, 3], [1]]).isEmpty)
    }

    /// Parts never leave a sliver below the node's minimum in front of a stored range.
    @Test func partsAreCarvedWithinTheNodesLimits() {
        let mib = Int64(Self.mib)
        let limits = TransferTuner.Limits(minBytes: mib, maxBytes: 8 * mib, defaultBytes: 4 * mib, maxInFlight: 4)
        let file = FileRun(index: 0, fileID: "f0", name: "a", source: URL(filePath: "/dev/null"), size: 20 * mib,
                           identity: nil, stored: ByteRanges([(4 * mib + mib / 2)..<(10 * mib)]))
        let run = SessionRun(uploadID: "u", limits: limits, files: [file])
        // The gap before the stored range is 4.5 MiB: a 4 MiB part would leave 0.5 MiB, so it takes all of it.
        #expect(run.carve(file, partBytes: 4 * mib) == 0..<(4 * mib + mib / 2))
        var second = file
        second.inFlight = [0..<(4 * mib + mib / 2)]
        #expect(run.carve(second, partBytes: 4 * mib) == (10 * mib)..<(14 * mib))
        // The file's last part may be short.
        var third = second
        third.inFlight.append((10 * mib)..<(19 * mib + 1))
        #expect(run.carve(third, partBytes: 64 * mib) == (19 * mib + 1)..<(20 * mib))
        // Larger than the node's maximum: clamped.
        #expect(run.carve(second, partBytes: 64 * mib)?.count == Int(8 * mib))
        // A stranded sliver can't be sent: empty.
        let stranded = FileRun(index: 0, fileID: "f0", name: "a", source: URL(filePath: "/dev/null"), size: 20 * mib,
                               identity: nil, stored: ByteRanges([0..<(4 * mib), (4 * mib + 10)..<(20 * mib)]))
        #expect(run.carve(stranded, partBytes: 4 * mib)?.isEmpty == true)
    }

    /// Worth: nothing is replaced that no person was asked about, and a record from before this still loads.
    @Test func onlyAnAnsweredQuestionReplaces() throws {
        let source = URL(filePath: "/dev/null")
        let record = ResumableUploader.plan([
            .init(source: source, relativePath: "new.txt", size: 1),
            .init(source: source, relativePath: "old.txt", size: 1, replaces: "\"g1-aa\""),
        ], vaultID: 1, into: "/docs")
        #expect(record.files.map(\.precondition) == [.reject, .replace("\"g1-aa\"")])
        #expect(record.files.map(\.confirmed) == [nil, true])
        #expect(record.files.allSatisfy { $0.hasOwnDate == true })
        // A copy made to send says nothing about the file's date.
        let copy = ResumableUploadRecord.File(source: source, relativePath: "a", path: "/a", size: 1, mimeType: nil,
                                              precondition: .createOnly)
        #expect(copy.hasOwnDate == nil && copy.confirmed == nil)
        #expect(!String(decoding: try JSONEncoder().encode(copy), as: UTF8.self).contains("confirmed"))
    }

    @Test func retryAfterAndDigestHeaders() {
        #expect(ResumableUploader.retryAfter("2") == .seconds(2))
        #expect(ResumableUploader.retryAfter("0.05") == .milliseconds(50))
        #expect(ResumableUploader.retryAfter("Wed, 21 Oct 2026 07:28:00 GMT") == .seconds(1))
        #expect(ResumableUploader.retryAfter(nil) == nil)
        let hex = String(repeating: "00", count: 32)
        #expect(ResumableUploader.contentDigest(hex: hex) == "sha-256=:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=:")
        #expect(ResumableUploader.isToken("up_1-A") && !ResumableUploader.isToken("../x") && !ResumableUploader.isToken(""))
    }

    @Test func aReturningVolumeMayHaveANewMountPointAndDeviceNumber() {
        let old = SourceIdentity(size: 4096, modifiedSeconds: 2200, modifiedNanoseconds: 1, inode: 12, device: 1)
        var returned = old
        returned.device = 11
        #expect(old.matches(returned, sameVolume: true))
        #expect(!old.matches(returned, sameVolume: false))
        returned.inode += 1
        #expect(!old.matches(returned, sameVolume: true))
        let root = URL(filePath: "/Volumes/Photos 2")
        #expect(UploadSourceVolume.path("trip/a.mov", on: root)?.path == "/Volumes/Photos 2/trip/a.mov")
        #expect(UploadSourceVolume.path("../wrong.mov", on: root) == nil)
        #expect(UploadSourceVolume.path("/wrong.mov", on: root) == nil)
    }

    @Test func checkpointPreservesItsShapeAndTheOriginalVolumeAcrossPages() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ResumableStore(directory: directory)
        let files = (0 ..< 513).map {
            ResumableUploadRecord.File(source: URL(filePath: "/Volumes/Photos/\($0).mov"), relativePath: "\($0).mov",
                                       path: "/films/\($0).mov", size: 8192, mimeType: nil, precondition: .reject)
        }
        var record = ResumableUploadRecord(vaultID: 1, directory: "/films", files: files,
                                           createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let file = directory.appending(path: "\(record.id.uuidString.lowercased()).json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(record).write(to: file)
        #expect(store.load(record.id) == record)

        record.files[512].sourceVolume = UploadSourceVolume(uuid: "disk", relativePath: "512.mov")
        record.files[512].stored = ByteRanges([0 ..< 4096])
        store.save(record)
        #expect(store.load(record.id) == record)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
    }
}
