import Foundation
import Synchronization
import Testing
import VHReplica

/// Ranged fetches of a dataless file (`NSFileProviderPartialContentFetching`) as ``ExtentReader`` answers them, against
/// an in-memory download, driven the way the system drives them for a POSIX read: a fetch at the first byte not yet
/// materialized, a few pages long.
///
/// Worth: catches a whole read of a large file turning into one round trip per page again (Desktop 0.12.0 read a 2 GiB
/// file at ~20 KiB/s), a small `dd` pulling far more than it read, an answer the system would refuse (unaligned, not
/// covering the fetch), bytes of one version answering for another, a download that outlives the fetch the system
/// cancelled, and extent files left behind.
@Suite struct ExtentReaderTests {
    static let mib: Int64 = 1 << 20

    /// The file's byte at `offset`.
    static func byte(_ offset: Int64) -> UInt8 { UInt8(truncatingIfNeeded: (offset &* 31 &+ 7) % 251) }

    /// A download: records each range asked and writes the file's bytes there (sparse; nothing at all with `data:
    /// false`, for multi-GiB reads). `fail` refuses some ranges; `gate` holds every download until it opens.
    final class Source: Sendable {
        let size: Int64
        let data: Bool
        let fail: @Sendable (Range<Int64>) -> FinderError?
        private let state = Mutex<(asked: [Range<Int64>], cancelled: Int)>(([], 0))
        let gate: Gate?

        init(size: Int64, data: Bool = true, gate: Gate? = nil,
             fail: @escaping @Sendable (Range<Int64>) -> FinderError? = { _ in nil }) {
            self.size = size
            self.data = data
            self.gate = gate
            self.fail = fail
        }

        var asked: [Range<Int64>] { state.withLock { $0.asked } }
        var cancelled: Int { state.withLock { $0.cancelled } }

        var download: ExtentReader.Download {
            { [self] range, file throws(FinderError) in
                state.withLock { $0.asked.append(range) }
                if let gate {
                    let opened = await gate.wait()
                    if !opened {
                        state.withLock { $0.cancelled += 1 }
                        throw .cancelled
                    }
                }
                if let failure = fail(range) { throw failure }
                let end = min(size, range.upperBound)
                guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil),
                      let handle = try? FileHandle(forWritingTo: file) else { throw .transient("no file") }
                defer { try? handle.close() }
                do {
                    if data {
                        try handle.seek(toOffset: UInt64(range.lowerBound))
                        try handle.write(contentsOf: Data((range.lowerBound..<end).map(ExtentReaderTests.byte)))
                    } else {
                        try handle.truncate(atOffset: UInt64(end))
                    }
                } catch {
                    throw .transient("write failed")
                }
                return range.lowerBound..<end
            }
        }
    }

    /// Holds downloads until opened; a waiting download whose task is cancelled returns false at once.
    final class Gate: Sendable {
        private let state = Mutex<(open: Bool, waiting: [Int: CheckedContinuation<Bool, Never>], next: Int)>((false, [:], 0))

        var waiting: Int { state.withLock { $0.waiting.count } }

        func open() {
            let waiting = state.withLock { state in
                state.open = true
                defer { state.waiting = [:] }
                return Array(state.waiting.values)
            }
            for waiter in waiting { waiter.resume(returning: true) }
        }

        func wait() async -> Bool {
            let ticket = state.withLock { state in
                state.next += 1
                return state.next
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
                    let now: Bool? = state.withLock { state in
                        if state.open { return true }
                        if Task.isCancelled { return false }
                        state.waiting[ticket] = waiter
                        return nil
                    }
                    if let now { waiter.resume(returning: now) }
                }
            } onCancel: {
                let waiter = state.withLock { $0.waiting.removeValue(forKey: ticket) }
                waiter?.resume(returning: false)
            }
        }

        /// Until `count` downloads wait here (yielding, no sleeps).
        func until(waiting count: Int) async {
            await ExtentReaderTests.spin { self.waiting >= count }
        }
    }

    final class Clock: Sendable {
        private let instant = Mutex(ContinuousClock.now)
        var now: ContinuousClock.Instant { instant.withLock { $0 } }
        func advance(_ by: Duration) { instant.withLock { $0 += by } }
    }

    /// Yields until `done` holds (at most 100 000 times; no sleeps).
    static func spin(until done: () -> Bool) async {
        var spins = 0
        while !done(), spins < 100_000 {
            spins += 1
            await Task.yield()
        }
    }

    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "vh-extents-\(UUID().uuidString)",
                                                                   directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func testing(_ change: (inout ExtentReader.Configuration) -> Void = { _ in }) -> ExtentReader.Configuration {
        var configuration = ExtentReader.Configuration()
        configuration.sweepsWhileIdle = false
        change(&configuration)
        return configuration
    }

    static let key = ExtentReader.Key(entryID: 7, version: "\"v1\"")

    /// Extents of 16 and 64 KiB, for reads whose bytes are checked.
    static let small = testing {
        $0.floor = 16 << 10
        $0.ceiling = 64 << 10
    }

    /// The system reading `span` with POSIX reads: a fetch of `page` bytes at the first byte not on disk, each answer
    /// checked against the system's rules, its range copied into the user-visible bytes (when `collect`) and the file
    /// deleted, as the system does.
    static func read(_ reader: ExtentReader, _ source: Source, key: ExtentReader.Key = key, span: Range<Int64>,
                     page: Int64, alignment: Int64, directory: URL, collect: Bool = true)
        async throws -> (fetches: Int, materialized: Int64, bytes: Data)
    {
        var offset = span.lowerBound
        var fetches = 0
        var materialized: Int64 = 0
        var bytes = Data()
        while offset < span.upperBound {
            let minimal = offset..<min(source.size, offset + page)
            let answer = try await reader.read(key, size: source.size, minimal: minimal, alignment: alignment,
                                               into: directory, download: source.download)
            fetches += 1
            #expect(answer.range.lowerBound <= minimal.lowerBound && answer.range.upperBound >= minimal.upperBound,
                    "\(answer.range) doesn't cover \(minimal)")
            #expect(answer.range.lowerBound % alignment == 0, "unaligned start \(answer.range)")
            #expect(answer.range.upperBound % alignment == 0 || answer.range.upperBound == source.size,
                    "unaligned end \(answer.range)")
            if collect {
                let handle = try FileHandle(forReadingFrom: answer.url)
                try handle.seek(toOffset: UInt64(offset))
                let take = Int(min(answer.range.upperBound, span.upperBound) - offset)
                bytes.append(try handle.read(upToCount: take) ?? Data())
                try handle.close()
            }
            materialized += Int64(answer.range.count)
            try FileManager.default.removeItem(at: answer.url)
            offset = answer.range.upperBound
        }
        return (fetches, materialized, bytes)
    }

    static func extentFiles(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? [])
            .filter { $0.hasPrefix("vh-extent-") }
    }

    // MARK: - Sizes

    /// A whole 2 GiB read in 16 KiB faults: 36 downloads (256 KiB, 1, 4, 16 MiB, then 64 MiB extents), not 131 072.
    @Test func aWholeReadOfALargeFileIsAFewLargeDownloads() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let size = 2048 * Self.mib
        let source = Source(size: size, data: false)
        let reader = ExtentReader(configuration: Self.testing())
        let result = try await Self.read(reader, source, span: 0..<size, page: 16384, alignment: 4096,
                                         directory: directory, collect: false)
        let asked = source.asked.sorted { $0.lowerBound < $1.lowerBound }
        #expect(asked.count == 36, "\(asked.count) downloads: \(asked.prefix(8))")
        #expect(asked.prefix(5).map(\.count) == [256 << 10, 1 << 20, 4 << 20, 16 << 20, 64 << 20])
        #expect(asked.allSatisfy { Int64($0.count) <= 64 * Self.mib })
        // Contiguous and exactly the file, no byte downloaded twice.
        #expect(zip(asked, asked.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        #expect(asked.first?.lowerBound == 0 && asked.last?.upperBound == size)
        #expect(result.materialized == size)
        #expect(result.fetches == 36, "the system asks once per extent")
        await reader.close()
        #expect(Self.extentFiles(in: directory).isEmpty)
    }

    /// The bytes handed over are the file's, at the right offsets, across extent and read-ahead boundaries.
    @Test func aSequentialReadReturnsTheFilesBytes() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let size: Int64 = 400_000
        let source = Source(size: size)
        let reader = ExtentReader(configuration: Self.small)
        let result = try await Self.read(reader, source, span: 0..<size, page: 4096, alignment: 4096,
                                         directory: directory)
        #expect(result.bytes == Data((0..<size).map(Self.byte)))
        #expect(source.asked.count == 7, "16 KiB, 64 KiB, then 64 KiB extents: \(source.asked)")
        await reader.close()
    }

    /// How 0.12.0 answered, kept as ``ExtentReader/Configuration/exact``: one download per fault.
    @Test func theExactConfigurationAnswersEachFaultAlone() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = Source(size: 256 << 10)
        let reader = ExtentReader(configuration: .exact)
        let result = try await Self.read(reader, source, span: 0..<source.size, page: 16384, alignment: 4096,
                                         directory: directory)
        #expect(source.asked.count == 16 && result.fetches == 16)
        #expect(source.asked.allSatisfy { $0.count == 16384 })
        #expect(result.bytes == Data((0..<source.size).map(Self.byte)))
        await reader.close()
    }

    /// A 1 MiB `dd` near the end of a 2 GiB file lands what it read and a little more, never the file.
    @Test func aSmallReadLandsAboutWhatItRead() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let size = 2048 * Self.mib
        let source = Source(size: size, data: false)
        let reader = ExtentReader(configuration: Self.testing())
        // One 1 MiB read (dd bs=1m), then the same in 16 KiB faults.
        let one = try await Self.read(reader, source, span: 2045 * Self.mib..<2046 * Self.mib, page: Self.mib,
                                      alignment: 4096, directory: directory, collect: false)
        #expect(one.materialized == Self.mib && source.asked == [2045 * Self.mib..<2046 * Self.mib])
        let paged = try await Self.read(reader, source, span: 1000 * Self.mib..<1001 * Self.mib, page: 16384,
                                        alignment: 4096, directory: directory, collect: false)
        #expect(paged.materialized <= 2 * Self.mib, "\(paged.materialized) bytes landed")
        let downloaded = source.asked.reduce(Int64(0)) { $0 + Int64($1.count) }
        #expect(downloaded <= 8 * Self.mib, "\(downloaded) bytes downloaded for two 1 MiB reads")
        await reader.close()
    }

    /// Faults all over a file (no sequential read) get one granule each and no read-ahead.
    @Test func randomReadsGetOneGranuleEach() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let size = 512 * Self.mib
        let source = Source(size: size, data: false)
        let reader = ExtentReader(configuration: Self.testing())
        for offset in [300, 7, 450, 120, 64, 500].map({ Int64($0) * Self.mib + 8192 }) {
            let answer = try await reader.read(Self.key, size: size, minimal: offset..<offset + 16384,
                                               alignment: 16384, into: directory, download: source.download)
            #expect(answer.range == (offset - 8192)..<(offset - 8192 + (256 << 10)))
            try FileManager.default.removeItem(at: answer.url)
        }
        #expect(source.asked.count == 6 && source.asked.allSatisfy { $0.count == 256 << 10 })
        #expect(await reader.held.allSatisfy { !$0.readAhead })
        await reader.close()
    }

    /// A larger alignment is the granule; the end of the file needn't be aligned.
    @Test func answersFollowTheAlignmentAndStopAtTheEnd() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let size = 3 * Self.mib + 100
        let source = Source(size: size)
        let reader = ExtentReader(configuration: Self.testing())
        let answer = try await reader.read(Self.key, size: size, minimal: 5000..<5001, alignment: Self.mib,
                                           into: directory, download: source.download)
        #expect(answer.range == 0..<Self.mib)
        let tail = try await reader.read(Self.key, size: size, minimal: size - 10..<size, alignment: Self.mib,
                                         into: directory, download: source.download)
        #expect(tail.range == 3 * Self.mib..<size)
        #expect(ExtentReader.Configuration.exact.floor == 1)
        await reader.close()
    }

    // MARK: - Sharing and versions

    /// Concurrent faults inside one extent being downloaded share that download.
    @Test func concurrentFetchesInsideAnExtentShareItsDownload() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = Gate()
        let source = Source(size: 4 * Self.mib, gate: gate)
        let reader = ExtentReader(configuration: Self.testing())
        let fetches = (0..<4).map { index in
            Task {
                let offset = Int64(index) * 16384
                return try await reader.read(Self.key, size: source.size, minimal: offset..<offset + 16384,
                                             alignment: 4096, into: directory, download: source.download)
            }
        }
        await gate.until(waiting: 1)
        for _ in 0..<1000 { await Task.yield() }
        gate.open()
        var urls = Set<URL>()
        for fetch in fetches {
            let answer = try await fetch.value
            #expect(answer.range == 0..<(256 << 10))
            urls.insert(answer.url)
        }
        #expect(source.asked == [0..<(256 << 10)])
        #expect(urls.count == 4, "each fetch gets a file of its own")
        await reader.close()
    }

    /// Bytes of one version never answer for another.
    @Test func versionsNeverShareExtents() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = Source(size: Self.mib)
        let reader = ExtentReader(configuration: Self.testing())
        let other = ExtentReader.Key(entryID: Self.key.entryID, version: "\"v2\"")
        _ = try await reader.read(Self.key, size: Self.mib, minimal: 0..<4096, alignment: 4096, into: directory,
                                  download: source.download)
        _ = try await reader.read(other, size: Self.mib, minimal: 0..<4096, alignment: 4096, into: directory,
                                  download: source.download)
        _ = try await reader.read(Self.key, size: Self.mib, minimal: 8192..<12288, alignment: 4096, into: directory,
                                  download: source.download)
        #expect(source.asked == [0..<(256 << 10), 0..<(256 << 10)], "the second v1 fetch was v1's extent")
        await reader.close()
    }

    // MARK: - Failures and cancellation

    /// A read-ahead that fails costs nothing: the fault it would have answered downloads for itself.
    @Test func aFailedReadAheadFallsBackToItsOwnDownload() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let failed = Mutex(false)
        let size: Int64 = 500_000
        let source = Source(size: size) { range in
            // The first read-ahead (at 80 KiB) fails once.
            guard range.lowerBound == 80 << 10 else { return nil }
            return failed.withLock { done in
                defer { done = true }
                return done ? nil : .serverUnreachable("dropped")
            }
        }
        let reader = ExtentReader(configuration: Self.small)
        let result = try await Self.read(reader, source, span: 0..<size, page: 4096, alignment: 4096,
                                         directory: directory)
        #expect(result.bytes == Data((0..<size).map(Self.byte)))
        #expect(failed.withLock { $0 })
        await reader.close()
        #expect(Self.extentFiles(in: directory).isEmpty)
    }

    /// The fetch's own download failing is the fetch's failure.
    @Test func aFailedDownloadIsTheFetchsError() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = Source(size: Self.mib) { _ in .versionNoLongerAvailable }
        let reader = ExtentReader(configuration: Self.testing())
        await #expect(throws: FinderError.versionNoLongerAvailable) {
            _ = try await reader.read(Self.key, size: Self.mib, minimal: 0..<4096, alignment: 4096, into: directory,
                                      download: source.download)
        }
        #expect(await reader.held.isEmpty)
        #expect(Self.extentFiles(in: directory).isEmpty)
    }

    /// A fetch the system cancels returns at once, and the download only it wanted stops.
    @Test func aCancelledFetchStopsItsDownload() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = Gate()
        let source = Source(size: 4 * Self.mib, gate: gate)
        let reader = ExtentReader(configuration: Self.testing())
        let fetch = Task {
            try await reader.read(Self.key, size: source.size, minimal: 0..<4096, alignment: 4096, into: directory,
                                  download: source.download)
        }
        await gate.until(waiting: 1)
        fetch.cancel()
        await #expect(throws: FinderError.cancelled) { _ = try await fetch.value }
        await reader.settle()
        #expect(source.cancelled == 1, "the download saw the cancellation")
        #expect(await reader.held.isEmpty)
        #expect(Self.extentFiles(in: directory).isEmpty)
    }

    /// One of two fetches waiting for a download is cancelled: the other still gets its answer.
    @Test func aCancelledFetchLeavesASharedDownloadRunning() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = Gate()
        let source = Source(size: 4 * Self.mib, gate: gate)
        let reader = ExtentReader(configuration: Self.testing())
        let first = Task {
            try await reader.read(Self.key, size: source.size, minimal: 0..<4096, alignment: 4096, into: directory,
                                  download: source.download)
        }
        await gate.until(waiting: 1)
        let second = Task {
            try await reader.read(Self.key, size: source.size, minimal: 8192..<12288, alignment: 4096,
                                  into: directory, download: source.download)
        }
        for _ in 0..<1000 { await Task.yield() }
        first.cancel()
        await #expect(throws: FinderError.cancelled) { _ = try await first.value }
        gate.open()
        let answer = try await second.value
        #expect(answer.range == 0..<(256 << 10))
        #expect(source.asked.count == 1 && source.cancelled == 0)
        await reader.close()
    }

    // MARK: - Lifetime

    /// Extents nobody asked for go after the idle time; leftovers of an earlier process go on first use.
    @Test func idleExtentsAndLeftoversGo() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let leftover = directory.appending(path: "vh-extent-earlier", directoryHint: .notDirectory)
        #expect(FileManager.default.createFile(atPath: leftover.path(percentEncoded: false), contents: Data([1])))
        let clock = Clock()
        let source = Source(size: 64 * Self.mib, data: false)
        let reader = ExtentReader(configuration: Self.testing(), now: { clock.now })
        _ = try await Self.read(reader, source, span: 0..<(2 << 20), page: 16384, alignment: 4096,
                                directory: directory, collect: false)
        #expect(!FileManager.default.fileExists(atPath: leftover.path(percentEncoded: false)))
        #expect(await reader.held.contains { $0.readAhead }, "a sequential read reads ahead")
        await reader.settle()
        clock.advance(.seconds(29))
        await reader.expire()
        #expect(await !reader.held.isEmpty)
        clock.advance(.seconds(2))
        await reader.expire()
        #expect(await reader.held.isEmpty)
        #expect(Self.extentFiles(in: directory).isEmpty)
    }

    /// A read-ahead dropped while its download writes, one that goes on all the same: the file it finishes goes too.
    @Test func aReadAheadDroppedWhileItIsWrittenLeavesNoFile() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = Clock()
        let gate = Gate()
        let source = Source(size: 64 * Self.mib, data: false)
        let (writing, tell) = AsyncStream.makeStream(of: Void.self)
        let reader = ExtentReader(configuration: Self.testing(), now: { clock.now })
        // 256 KiB, then 1 MiB: the second continues the first, so the next one is read ahead.
        for offset in [0, 256 << 10] as [Int64] {
            let answer = try await reader.read(Self.key, size: source.size, minimal: offset..<offset + 4096, alignment: 4096,
                                               into: directory) { range, file throws(FinderError) in
                let covered = try await source.download(range, file)
                guard range.lowerBound > 256 << 10 else { return covered }
                tell.yield()
                // In a task of its own, which the drop doesn't cancel.
                _ = await Task { await gate.wait() }.value
                return try await source.download(range, file)
            }
            try FileManager.default.removeItem(at: answer.url)
        }
        var started = writing.makeAsyncIterator()
        await started.next()
        clock.advance(.seconds(31))
        await reader.expire()
        #expect(await reader.held.isEmpty)
        #expect(Self.extentFiles(in: directory).isEmpty, "dropped with its extent")
        gate.open()
        await reader.settle()
        #expect(source.asked.count == 4, "written once more after the drop: \(source.asked)")
        #expect(Self.extentFiles(in: directory).isEmpty)
    }

    /// The read moving on drops the extents behind it: a whole read holds at most two.
    @Test func aWholeReadHoldsAtMostTwoExtents() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let size = 512 * Self.mib
        let source = Source(size: size, data: false)
        let reader = ExtentReader(configuration: Self.testing())
        var offset: Int64 = 0
        var most = 0
        while offset < size {
            let answer = try await reader.read(Self.key, size: size, minimal: offset..<offset + 16384,
                                               alignment: 4096, into: directory, download: source.download)
            try FileManager.default.removeItem(at: answer.url)
            most = max(most, await reader.held.count)
            offset = answer.range.upperBound
        }
        #expect(most <= 2, "held \(most) extents at once")
        await reader.close()
        #expect(await reader.held.isEmpty)
    }
}
