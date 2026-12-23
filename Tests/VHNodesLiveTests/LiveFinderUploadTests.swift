import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
import VHContract
import VHCore
import VHFinder
import VHIdentity
import VHNodes
import VHReplica
import VHTransport

/// A file added through Finder, through the extension's own write code (``VaultReplica/create(_:contents:mayAlreadyExist:)``
/// and ``VaultReplica/modify(_:base:changes:failOnConflict:)``) against a real daemon: the server has its thumbnails
/// soon after, without anyone asking for them first, as for a web upload; and the extension's thumbnail fetch
/// (``VaultReplica/thumbnails(for:size:each:)``, ``ThumbnailFetcher``) hands them to Finder.
///
/// Covers the three ways the system hands a new file over: created with its contents (small: one `PUT`; over 8 MiB: a
/// resumable session), and created empty, its contents following as a modification.
///
/// Skipped unless `VH_LIVE_NODE` is set. Needs a node whose thumbnail formats include PNG (the interop instance's do).
@Suite(.enabled(if: LiveNode.isConfigured, "set VH_LIVE_NODE=<host:port> to run against a live daemon"),
       .serialized, .timeLimit(.minutes(5)))
struct LiveFinderUploadTests {
    @Test func filesAddedThroughTheReplicaGetThumbnailsWithoutBeingAsked() async throws {
        try await LiveDevice.with(tag: "live-finder-upload") { device in
            let files = try LiveFiles()
            let lanes = try device.lanes()
            let session = LiveTransferTests.session(device.node(), keys: device.keys)
            let events = Recorder(session.events)
            await session.start()
            try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil,
                         "the session never came online: \(events.all)")
            let link = LiveReplicaLink(session: session, lanes: lanes)
            defer { Task { await link.close() } }
            let replica = try VaultReplica(vaultID: device.vault, link: link, storeURL: nil, macName: "live")

            let root = try await replica.list(.root, page: .first, pageSize: 100_000).items
            let folder: FinderItem = if let live = root.first(where: { $0.name == "live" && $0.kind == .directory }) {
                live
            } else {
                try await replica.create(.init(name: "live", parent: .root, kind: .directory), contents: nil,
                                         mayAlreadyExist: true)
            }
            let tag = UUID().uuidString.prefix(8)
            let small = try Self.png(files.folder.appending(path: "small.png"), width: 640, height: 400)
            let large = try Self.png(files.folder.appending(path: "large.png"), width: 2400, height: 1800)
            let largeSize = try #require(try large.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            try #require(largeSize > 8 << 20, "the large PNG must take the resumable lane (\(largeSize) bytes)")

            // Created with contents: one PUT, and a resumable session.
            let one = try await replica.create(.init(name: "fp-up-\(tag)-small.png", parent: .entry(folder.entryID),
                                                     kind: .file), contents: small)
            let resumable = try await replica.create(.init(name: "fp-up-\(tag)-large.png",
                                                           parent: .entry(folder.entryID), kind: .file),
                                                     contents: large)
            // Created empty, the contents following.
            let empty = try await replica.create(.init(name: "fp-up-\(tag)-later.png", parent: .entry(folder.entryID),
                                                       kind: .file), contents: nil)
            let later = try await replica.modify(.entry(empty.entryID), base: empty.version,
                                                 changes: .init(contents: small)).item
            let made = [one, resumable, later]

            // The upload's own thumbnail task, not a request, must make them: wait, then ask once. `queued` on the
            // first ask means nothing was made at upload (the ask itself queues it).
            try await Task.sleep(for: .seconds(4))
            let first = try await lanes.thumbnailStatus(
                vaultID: device.vault, items: made.map { .init(key: "e\($0.entryID)", path: $0.path) }, size: 256)
            print("[live] thumbnail status 4 s after upload: "
                  + made.map { "\($0.name)=\(first["e\($0.entryID)"].map(\.status.rawValue) ?? "none")" }
                    .joined(separator: ", "))
            for item in made {
                #expect(first["e\(item.entryID)"] == .init(.ready, size: 256),
                        "\(item.name): \(String(describing: first["e\(item.entryID)"])) 4 s after its upload")
            }

            // The extension's fetch hands Finder the node's render: a JPEG for each. 280 px (140 pt at 2x) isn't a size
            // the node keeps; it is rounded up to 512 (0.12.0 asked for 280, which the node never reports ready).
            let got = Got()
            await replica.thumbnails(for: made.map { .entry($0.entryID) }, size: 280) {
                got.add($0, $1, $2)
            }
            for item in made {
                let answer = got.answers[.entry(item.entryID)]
                #expect(answer?.data.map { $0.starts(with: [0xFF, 0xD8]) } == true,
                        "\(item.name): no thumbnail (\(String(describing: answer)))")
            }

            for item in made {
                let current = try await replica.item(.entry(item.entryID))
                try await replica.delete(.entry(item.entryID), base: current.version, recursive: false)
            }
            await replica.close()
        }
    }

    /// A video added the same way: whether the node made its poster at upload (the first ask says), and that Finder's
    /// thumbnail fetch gets it once asked (the media helper must be installed; skipped otherwise).
    @Test func videoAddedThroughTheReplicaGetsItsPosterWhenAsked() async throws {
        try await LiveDevice.with(tag: "live-finder-upload") { device in
            let files = try LiveFiles()
            let lanes = try device.lanes()
            let session = LiveTransferTests.session(device.node(), keys: device.keys)
            let events = Recorder(session.events)
            await session.start()
            try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil,
                         "the session never came online: \(events.all)")
            let link = LiveReplicaLink(session: session, lanes: lanes)
            defer { Task { await link.close() } }
            let replica = try VaultReplica(vaultID: device.vault, link: link, storeURL: nil, macName: "live")
            let root = try await replica.list(.root, page: .first, pageSize: 100_000).items
            let folder = try await replica.create(.init(name: "live", parent: .root, kind: .directory), contents: nil,
                                                  mayAlreadyExist: true)
            _ = root
            let movie = try await Self.mp4(files.folder.appending(path: "clip.mp4"))
            let made = try await replica.create(.init(name: "fp-up-\(UUID().uuidString.prefix(8)).mp4",
                                                      parent: .entry(folder.entryID), kind: .file), contents: movie)
            try await Task.sleep(for: .seconds(4))
            let key = VaultLanes.ThumbnailItem(key: "v", path: made.path)
            let status = try await lanes.thumbnailStatus(vaultID: device.vault, items: [key], size: 256)["v"]?.status
            print("[live] video poster status 4 s after upload: \(status.map(\.rawValue) ?? "none")")
            if status == .unsupported {
                print("[live] the node has no media helper: poster not checked")
            } else {
                // Finder's thumbnail fetch waits for a render still queued.
                let got = Got()
                await replica.thumbnails(for: [.entry(made.entryID)], size: 256) { got.add($0, $1, $2) }
                let answer = got.answers[.entry(made.entryID)]
                print("[live] video poster through the replica: \(answer?.data.map { "\($0.count) bytes" } ?? "none")")
                #expect(answer?.data.map { $0.starts(with: [0xFF, 0xD8]) } == true)
            }
            let current = try await replica.item(.entry(made.entryID))
            try await replica.delete(.entry(made.entryID), base: current.version, recursive: false)
            await replica.close()
        }
    }

    /// A one-second H.264 movie of a few solid frames.
    static func mp4(_ url: URL) async throws -> URL {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240,
        ])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<10 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(frame * 25), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed, "\(String(describing: writer.error))")
        return url
    }

    /// A PNG of `width` x `height` noise (incompressible, so its size is about 4 bytes a pixel).
    static func png(_ url: URL, width: Int, height: Int) throws -> URL {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            pixels[index] = UInt8(truncatingIfNeeded: state)
            pixels[index + 1] = UInt8(truncatingIfNeeded: state >> 8)
            pixels[index + 2] = UInt8(truncatingIfNeeded: state >> 16)
        }
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString,
                                                                       1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return url
    }

    final class Got: Sendable {
        struct Answer: Sendable {
            var data: Data?
            var error: FinderError?
        }

        private let state = Mutex<[FinderItemID: Answer]>([:])
        var answers: [FinderItemID: Answer] { state.withLock { $0 } }
        func add(_ id: FinderItemID, _ data: Data?, _ error: FinderError?) {
            state.withLock { $0[id] = Answer(data: data, error: error) }
        }
    }
}
