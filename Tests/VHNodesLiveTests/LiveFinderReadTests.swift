import CryptoKit
import Foundation
import Testing
import VHContract
import VHCore
import VHFinder
import VHIdentity
import VHNodes
import VHReplica
import VHTransport

/// The File Provider's read of a dataless file, through the extension's own fetch code (``VaultReplica/fetchRange``,
/// ``ExtentReader``) against a real daemon, driven the way the system drives it for `cat`: a ranged fetch at the first
/// byte not yet materialized, one fault (16 KiB, 4 KiB aligned) long. Measures the whole read against the app's own
/// download of the same file (`/download/content`, one stream), and the old exact answers over the first
/// `VH_LIVE_FINDER_EXACT_MIB` MiB. The system's own cost per fetch (XPC, cloning each answer) isn't in these numbers.
///
/// Skipped unless `VH_LIVE_NODE` is set. `VH_LIVE_FINDER_MIB` sets the file size (default 512).
@Suite(.enabled(if: LiveNode.isConfigured, "set VH_LIVE_NODE=<host:port> to run against a live daemon"),
       .serialized, .timeLimit(.minutes(20)))
struct LiveFinderReadTests {
    static let environment = ProcessInfo.processInfo.environment
    static let size = (Int64(environment["VH_LIVE_FINDER_MIB"] ?? "") ?? 512) * mib
    static let exactSpan = (Int64(environment["VH_LIVE_FINDER_EXACT_MIB"] ?? "") ?? 8) * mib

    @Test func sequentialReadOfADatalessFile() async throws {
        try await LiveDevice.with(tag: "live-finder-read") { device in
            let files = try LiveFiles()
            let (source, digest) = try files.random("read.bin", size: Self.size, seed: 0xF1DE)
            let lanes = try device.lanes()
            let name = "fp-read-\(UUID().uuidString.prefix(8)).bin"
            let path = "/live/\(name)"
            let put = try await lanes.putContent(vaultID: device.vault, path: path, from: source, precondition: .create)
            guard case .committed = put else { throw LiveFailure("upload: \(put)") }

            let session = LiveTransferTests.session(device.node(), keys: device.keys)
            let events = Recorder(session.events)
            await session.start()
            try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil,
                         "the session never came online: \(events.all)")
            let link = LiveReplicaLink(session: session, lanes: lanes)
            defer { Task { await link.close() } }

            // The app's download of the same file: the reference rate.
            let started = liveNow()
            let whole = try await lanes.downloadContent(vaultID: device.vault, path: path,
                                                        to: files.folder.appending(path: "whole.bin"))
            let appSeconds = liveNow() - started
            #expect(whole.length == Self.size)
            try? FileManager.default.removeItem(at: files.folder.appending(path: "whole.bin"))

            let directory = files.folder.appending(path: "provider", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            // Now: a whole read through the extension's fetch code.
            let replica = try VaultReplica(vaultID: device.vault, link: link, storeURL: nil, macName: "live")
            let item = try await Self.find(name, in: replica)
            let now = try await Self.systemRead(replica, item, span: 0..<Self.size, into: directory)
            #expect(now.sha256 == digest, "the bytes read through the replica are the file's")

            // Before: exact answers (Desktop 0.12.0), over the start of the file only.
            let exact = try VaultReplica(vaultID: device.vault, link: link, storeURL: nil, macName: "live",
                                         extents: .exact)
            let exactItem = try await Self.find(name, in: exact)
            let before = try await Self.systemRead(exact, exactItem, span: 0..<Self.exactSpan, into: directory)

            let rate = { (bytes: Int64, seconds: Double) in Double(bytes) / seconds / 1e6 }
            print(String(format: "[live] finder read, %lld MiB: app download %.1f MB/s; replica now %.1f MB/s "
                         + "(%d fetches); exact answers %.2f MB/s over %lld MiB (%d fetches)",
                         Self.size / mib, rate(Self.size, appSeconds), rate(Self.size, now.seconds), now.fetches,
                         rate(Self.exactSpan, before.seconds), Self.exactSpan / mib, before.fetches))
            #expect(now.fetches < 64, "\(now.fetches) fetches for \(Self.size / mib) MiB")
            #expect(rate(Self.size, now.seconds) >= 0.4 * rate(Self.size, appSeconds),
                    "the replica's read is far slower than the app's download")
            try await replica.delete(.entry(item.entryID), base: item.version, recursive: false)
            await exact.close()
            await replica.close()
            #expect(Self.leftovers(in: directory).isEmpty, "extent files left: \(Self.leftovers(in: directory))")
        }
    }

    /// The item named `name` in `/live`, listed the way Finder does.
    static func find(_ name: String, in replica: VaultReplica) async throws -> FinderItem {
        let root = try await replica.list(.root, page: .first, pageSize: 100_000).items
        let folder = try #require(root.first { $0.name == "live" && $0.kind == .directory }, "no /live")
        let items = try await replica.list(.entry(folder.entryID), page: .first, pageSize: 100_000).items
        return try #require(items.first { $0.name == name }, "\(name) isn't listed in /live")
    }

    /// Reads `span` as the system does for a POSIX read of a dataless file, hashing what each answer adds and deleting
    /// the answer as the system does after cloning it.
    static func systemRead(_ replica: VaultReplica, _ item: FinderItem, span: Range<Int64>, into directory: URL)
        async throws -> (seconds: Double, fetches: Int, sha256: String)
    {
        var hasher = SHA256()
        var offset = span.lowerBound
        var fetches = 0
        let started = liveNow()
        while offset < span.upperBound {
            let minimal = offset..<min(item.size, offset + 16384)
            let fetched = try await replica.fetchRange(.entry(item.entryID), version: item.version, minimal: minimal,
                                                       alignment: 4096, strict: false, into: directory)
            fetches += 1
            try #require(fetched.range.lowerBound <= offset && fetched.range.upperBound > offset,
                         "\(fetched.range) doesn't cover \(minimal)")
            let handle = try FileHandle(forReadingFrom: fetched.url)
            try handle.seek(toOffset: UInt64(offset))
            let end = min(fetched.range.upperBound, span.upperBound)
            while offset < end {
                let chunk = try handle.read(upToCount: Int(min(Int64(4 << 20), end - offset))) ?? Data()
                guard !chunk.isEmpty else { throw LiveFailure("short answer at \(offset)") }
                hasher.update(data: chunk)
                offset += Int64(chunk.count)
            }
            try handle.close()
            try FileManager.default.removeItem(at: fetched.url)
        }
        let seconds = liveNow() - started
        return (seconds, fetches, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    static func leftovers(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? [])
            .filter { $0.hasPrefix("vh-extent-") }
    }
}

/// A ``ReplicaLink`` over a test's own session and lanes (``NodeLink`` reads the app's registry and keychain group).
struct LiveReplicaLink: ReplicaLink {
    let session: NodeSession
    let lanes: VaultLanes

    func send<R: WsRequest>(_ request: R.Type, payload: R.Payload, during operation: FinderError.Operation)
        async throws(FinderError) -> R.Response
    {
        do throws(WsError) {
            return try await session.send(request, payload: payload)
        } catch {
            throw FinderError(error, during: operation)
        }
    }

    func withLanes<T: Sendable>(during operation: FinderError.Operation,
                                _ body: @Sendable (VaultLanes) async throws(TransferError) -> T)
        async throws(FinderError) -> T
    {
        do throws(TransferError) {
            return try await body(lanes)
        } catch {
            throw FinderError(error, during: operation)
        }
    }

    func close() async {
        lanes.invalidate()
        await session.stop()
    }
}
