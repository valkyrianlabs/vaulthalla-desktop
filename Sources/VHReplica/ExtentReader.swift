public import Foundation

/// Answers one replica's ranged fetches (`NSFileProviderPartialContentFetching`) with extents sized for the network
/// rather than for the page the system faulted on, and reads ahead while a file is read in order.
///
/// A POSIX read of a dataless file (`cat`, `dd`, an app streaming it) reaches the extension as one ranged fetch per
/// fault, each for a few pages at the system's alignment. Answered exactly, a whole read is thousands of round trips:
/// Desktop 0.12.0 read a 2 GiB file at ~20 KiB/s on the LAN, while ranged reads were quick. The system lets the
/// extension return more than it asked for (the retrieved range "can be larger than the requestedRange", aligned, its
/// end unaligned only at the end of the file), so:
///
/// - **Extents.** A fetch nowhere near an earlier one gets one granule around it (``Configuration/floor``, or the
///   alignment when larger): a small `dd` still lands about what it read.
/// - **Growth.** A fetch that starts where the key's last extent ended continues a sequential read: its extent is
///   ``Configuration/growth`` times the last one, up to ``Configuration/ceiling``.
/// - **Read-ahead.** Once a read is sequential, answering from an extent starts the next one, so the network keeps
///   going while the system copies and the reader consumes (``Configuration/readAhead``).
/// - **Coalescing.** Fetches inside an extent being downloaded (the system issues them concurrently) wait for it
///   instead of downloading the same bytes again.
///
/// Extents are files in the domain's temporary directory, at the file's offsets; every answer is a clone of one (the
/// system clones and deletes what it is given; a clone on APFS shares the blocks). An extent goes once the read moved
/// past it, after ``Configuration/idle`` unused, when its download fails, and on ``close()``. Keys carry the content
/// version, and every download is conditional on it (`If-Range`): bytes of one version never answer for another.
///
/// Cancellation: a fetch the system cancels returns ``FinderError/cancelled`` at once; the download it started stops
/// when no other fetch waits for it. A read-ahead runs on until it completes or idles out.
public actor ExtentReader {
    public struct Configuration: Sendable {
        /// The smallest extent: what a fetch with no sequential read before it gets (rounded up to the alignment).
        public var floor: Int64 = 256 << 10
        /// The largest extent.
        public var ceiling: Int64 = 64 << 20
        /// How much larger each extent of a sequential read is than the one before.
        public var growth: Int64 = 4
        /// Whether a sequential read downloads its next extent before the system asks for it.
        public var readAhead = true
        /// How long an extent nobody asked for stays (a read-ahead the reader never reached, the last extent read).
        public var idle: Duration = .seconds(30)
        /// Files read at once whose extents are kept; the least recently read beyond this go.
        public var keys = 8
        /// Whether a task drops idle extents while no fetch comes (tests call ``expire()`` instead).
        public var sweepsWhileIdle = true

        public init() {}

        /// Exactly the system's ranges, aligned: no larger extents, no read-ahead (how Desktop 0.12.0 answered; kept
        /// for comparisons).
        public static var exact: Configuration {
            var configuration = Configuration()
            configuration.floor = 1
            configuration.ceiling = 1
            configuration.growth = 1
            configuration.readAhead = false
            return configuration
        }
    }

    /// One version of one file.
    public struct Key: Hashable, Sendable {
        public var entryID: Int64
        /// The content version the bytes belong to (the strong ETag the download is conditional on).
        public var version: String

        public init(entryID: Int64, version: String) {
            self.entryID = entryID
            self.version = version
        }
    }

    /// Downloads `range` of the key's version into `file` (creating it; sparse, at the same offsets) and returns the
    /// range it wrote there. Throws ``FinderError/versionNoLongerAvailable`` when the file is no longer that version.
    public typealias Download = @Sendable (_ range: Range<Int64>, _ file: URL) async throws(FinderError) -> Range<Int64>

    /// What a fetch is answered with: a file of the system's own (delete nothing after handing it over) holding
    /// `range` at the same offsets.
    public struct Answer: Hashable, Sendable {
        public var url: URL
        public var range: Range<Int64>
    }

    private struct Extent {
        let key: Key
        /// What was asked of the download.
        let range: Range<Int64>
        let file: URL
        let readAhead: Bool
        var task: Task<Void, Never>?
        /// What the download wrote, once it completed.
        var covered: Range<Int64>?
        var waiters: [Int: CheckedContinuation<Range<Int64>, any Error>] = [:]
        var lastUse: ContinuousClock.Instant

        /// The bytes it holds, or will once its download completes.
        var span: Range<Int64> { covered ?? range }
    }

    /// Where a key's read stands.
    private struct Stream {
        /// The end of its furthest extent.
        var end: Int64
        /// That extent's size, before the end of the file cut it.
        var size: Int64
        /// Whether its last fetch continued from the extent before.
        var sequential: Bool
        var fileSize: Int64
        var granule: Int64
        var directory: URL
        var download: Download
        var lastUse: ContinuousClock.Instant
    }

    static let filePrefix = "vh-extent-"

    private let configuration: Configuration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var extents: [Int: Extent] = [:]
    /// Every download that hasn't returned yet, those of dropped extents too.
    private var downloads: [Int: Task<Void, Never>] = [:]
    private var streams: [Key: Stream] = [:]
    private var serial = 0
    private var cleaned: Set<String> = []
    private var sweeper: Task<Void, Never>?

    public init(configuration: Configuration = Configuration(),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.configuration = configuration
        self.now = now
    }

    /// Answers a fetch of `minimal` from `key` (a file of `size` bytes) with a range that covers it, aligned to
    /// `alignment` (a power of two; the end may be the file's), as a new file in `directory`.
    public func read(_ key: Key, size: Int64, minimal: Range<Int64>, alignment: Int64, into directory: URL,
                     download: @escaping Download) async throws(FinderError) -> Answer {
        if Task.isCancelled { throw .cancelled }
        removeLeftovers(in: directory)
        expire()
        let wanted = minimal.lowerBound..<min(size, max(minimal.upperBound, minimal.lowerBound + 1))
        let granule = Self.granule(alignment: alignment, floor: configuration.floor)

        // An extent of this version that holds the range, or is downloading it.
        if let id = covering(key, wanted),
           let answer = try await answer(from: id, wanted: wanted, alignment: alignment, size: size, joined: true) {
            return answer
        }
        let range = plan(key, size: size, wanted: wanted, granule: granule, directory: directory, download: download)
        let id = start(key, range: range, directory: directory, readAhead: false, download: download)
        if let answer = try await answer(from: id, wanted: wanted, alignment: alignment, size: size, joined: false) {
            return answer
        }
        // The node sent less than the extent (or the extent went meanwhile): exactly what was asked, unshared.
        let exact = Self.aligned(minimal, to: alignment, size: size)
        let file = directory.appending(path: "vh-\(UUID().uuidString).partial", directoryHint: .notDirectory)
        do throws(FinderError) {
            return Answer(url: file, range: try await download(exact, file))
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// Drops every extent (their downloads stop) and forgets every read.
    public func close() {
        for id in Array(extents.keys) { drop(id) }
        streams = [:]
        sweeper?.cancel()
        sweeper = nil
    }

    /// Drops extents unused for ``Configuration/idle`` and reads beyond ``Configuration/keys``.
    public func expire() {
        let now = now()
        let idle = configuration.idle
        for (id, extent) in extents where extent.waiters.isEmpty {
            let streamIdle = streams[extent.key].map { now - $0.lastUse >= idle } ?? true
            if now - extent.lastUse >= idle, extent.covered != nil || streamIdle { drop(id) }
        }
        for (key, stream) in streams where now - stream.lastUse >= idle && !extents.values.contains(where: { $0.key == key }) {
            streams[key] = nil
        }
        while streams.count > max(1, configuration.keys),
              let oldest = streams.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            streams[oldest] = nil
            for (id, extent) in extents where extent.key == oldest && extent.waiters.isEmpty { drop(id) }
        }
    }

    /// What is held: the extents (asked range, done) of every key, for tests.
    public var held: [(key: Key, range: Range<Int64>, done: Bool, readAhead: Bool)] {
        extents.sorted { $0.key < $1.key }.map { ($0.value.key, $0.value.range, $0.value.covered != nil, $0.value.readAhead) }
    }

    /// Returns once every download has ended, a dropped one too, and its file is where it stays: for tests.
    public func settle() async {
        while let download = downloads.values.first { await download.value }
    }

    // MARK: - Planning

    /// `range` widened to multiples of `alignment` (a power of two the system picks), the end capped at `size`.
    public static func aligned(_ range: Range<Int64>, to alignment: Int64, size: Int64) -> Range<Int64> {
        let step = max(1, alignment)
        let start = (range.lowerBound / step) * step
        let wanted = max(range.upperBound, range.lowerBound + 1)
        let end = min(size, ((wanted + step - 1) / step) * step)
        return start..<max(end, min(size, start + 1))
    }

    /// The extent unit: the floor rounded up to a multiple of the alignment.
    static func granule(alignment: Int64, floor: Int64) -> Int64 {
        let step = max(1, alignment)
        return max(step, (max(1, floor) + step - 1) / step * step)
    }

    /// The extent a fetch of `wanted` starts, and the read it continues or begins.
    private func plan(_ key: Key, size: Int64, wanted: Range<Int64>, granule: Int64, directory: URL,
                      download: @escaping Download) -> Range<Int64> {
        let start = wanted.lowerBound / granule * granule
        var extent = granule
        var sequential = false
        if let stream = streams[key], wanted.lowerBound >= stream.end,
           wanted.lowerBound < stream.end + max(stream.size, granule) {
            extent = grown(stream.size, granule: granule)
            sequential = true
        }
        let end = min(size, max(start + extent, (wanted.upperBound + granule - 1) / granule * granule))
        streams[key] = Stream(end: end, size: extent, sequential: sequential, fileSize: size, granule: granule,
                              directory: directory, download: download, lastUse: now())
        return start..<end
    }

    private func grown(_ size: Int64, granule: Int64) -> Int64 {
        let ceiling = max(granule, configuration.ceiling / granule * granule)
        let (product, overflow) = size.multipliedReportingOverflow(by: max(1, configuration.growth))
        return min(ceiling, max(granule, overflow ? ceiling : product))
    }

    /// An extent of `key` that holds, or is downloading, all of `wanted`; a completed one first.
    private func covering(_ key: Key, _ wanted: Range<Int64>) -> Int? {
        let candidates = extents.filter {
            $0.value.key == key && $0.value.span.lowerBound <= wanted.lowerBound
                && $0.value.span.upperBound >= wanted.upperBound
        }
        return (candidates.first { $0.value.covered != nil } ?? candidates.first)?.key
    }

    /// Whether `covered` answers a fetch of `wanted`: it covers it, and is aligned (the end may be the file's).
    static func answers(_ covered: Range<Int64>, _ wanted: Range<Int64>, alignment: Int64, size: Int64) -> Bool {
        let step = max(1, alignment)
        return covered.lowerBound <= wanted.lowerBound && covered.upperBound >= wanted.upperBound
            && covered.lowerBound % step == 0 && (covered.upperBound % step == 0 || covered.upperBound == size)
    }

    // MARK: - Extents

    private func start(_ key: Key, range: Range<Int64>, directory: URL, readAhead: Bool,
                       download: @escaping Download) -> Int {
        serial += 1
        let id = serial
        let file = directory.appending(path: "\(Self.filePrefix)\(UUID().uuidString)", directoryHint: .notDirectory)
        extents[id] = Extent(key: key, range: range, file: file, readAhead: readAhead, lastUse: now())
        let task = Task { [weak self] in
            let result: Result<Range<Int64>, FinderError>
            do throws(FinderError) {
                result = .success(try await download(range, file))
            } catch {
                result = .failure(error)
            }
            if let self {
                await self.complete(id, result, file: file)
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
        extents[id]?.task = task
        downloads[id] = task
        scheduleSweep()
        return id
    }

    private func complete(_ id: Int, _ result: Result<Range<Int64>, FinderError>, file: URL) {
        downloads[id] = nil
        guard var extent = extents[id] else {
            // Dropped while downloading: the file the download made goes too.
            try? FileManager.default.removeItem(at: file)
            return
        }
        let waiters = extent.waiters
        extent.waiters = [:]
        extent.task = nil
        switch result {
        case .success(let covered):
            extent.covered = covered
            extent.lastUse = now()
            extents[id] = extent
            for waiter in waiters.values { waiter.resume(returning: covered) }
        case .failure(let error):
            extents[id] = nil
            try? FileManager.default.removeItem(at: file)
            for waiter in waiters.values { waiter.resume(throwing: error) }
        }
    }

    /// Removes an extent: its download stops, its file goes, and whoever waits for it hears it went.
    private func drop(_ id: Int) {
        guard let extent = extents.removeValue(forKey: id) else { return }
        extent.task?.cancel()
        try? FileManager.default.removeItem(at: extent.file)
        for waiter in extent.waiters.values {
            waiter.resume(throwing: FinderError.transient("The download was dropped."))
        }
    }

    /// The answer from extent `id`, or nil when it can't give one (it failed, went, or doesn't cover the fetch) and the
    /// caller should download itself. `joined`: another fetch started it, so its failure isn't this fetch's.
    private func answer(from id: Int, wanted: Range<Int64>, alignment: Int64, size: Int64, joined: Bool)
        async throws(FinderError) -> Answer?
    {
        let covered: Range<Int64>
        do throws(FinderError) {
            covered = try await wait(id)
        } catch {
            if Task.isCancelled { throw .cancelled }
            if joined { return nil }
            throw error
        }
        guard Self.answers(covered, wanted, alignment: alignment, size: size), let extent = extents[id] else {
            return nil
        }
        let url = extent.file.deletingLastPathComponent()
            .appending(path: "vh-\(UUID().uuidString).partial", directoryHint: .notDirectory)
        do {
            // A clone on APFS: the blocks are shared, nothing is copied.
            try FileManager.default.copyItem(at: extent.file, to: url)
        } catch {
            drop(id)
            return nil
        }
        used(id)
        return Answer(url: url, range: covered)
    }

    /// Waits for extent `id`'s download; returns at once with ``FinderError/cancelled`` when this task is cancelled.
    private func wait(_ id: Int) async throws(FinderError) -> Range<Int64> {
        guard let extent = extents[id] else { throw .transient("The download was dropped.") }
        if let covered = extent.covered { return covered }
        serial += 1
        let ticket = serial
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Range<Int64>, any Error>) in
                    enlist(id, ticket, waiter)
                }
            } onCancel: {
                Task { await self.withdraw(id, ticket) }
            }
        } catch let error as FinderError {
            throw error
        } catch {
            throw .cancelled
        }
    }

    private func enlist(_ id: Int, _ ticket: Int, _ waiter: CheckedContinuation<Range<Int64>, any Error>) {
        guard !Task.isCancelled else {
            waiter.resume(throwing: FinderError.cancelled)
            return abandonIfUnwanted(id)
        }
        guard var extent = extents[id] else {
            return waiter.resume(throwing: FinderError.transient("The download was dropped."))
        }
        if let covered = extent.covered { return waiter.resume(returning: covered) }
        extent.waiters[ticket] = waiter
        extents[id] = extent
    }

    /// A waiting fetch was cancelled: it returns now; a download only it wanted stops.
    private func withdraw(_ id: Int, _ ticket: Int) {
        guard var extent = extents[id], let waiter = extent.waiters.removeValue(forKey: ticket) else { return }
        extents[id] = extent
        waiter.resume(throwing: FinderError.cancelled)
        abandonIfUnwanted(id)
    }

    /// Stops a fetch's own download that no fetch waits for any more (a read-ahead runs on).
    private func abandonIfUnwanted(_ id: Int) {
        guard let extent = extents[id], extent.waiters.isEmpty, extent.covered == nil, !extent.readAhead else { return }
        drop(id)
    }

    /// Extent `id` answered a fetch: the read moved past what lies before it, and a sequential read gets its next
    /// extent started.
    private func used(_ id: Int) {
        guard var extent = extents[id] else { return }
        let instant = now()
        extent.lastUse = instant
        extents[id] = extent
        let key = extent.key
        for (other, held) in extents where other != id && held.key == key && held.covered != nil
            && held.span.upperBound <= extent.range.lowerBound && held.waiters.isEmpty {
            drop(other)
        }
        guard var stream = streams[key] else { return }
        stream.lastUse = instant
        streams[key] = stream
        let from = extent.span.upperBound
        guard configuration.readAhead, stream.sequential, from < stream.fileSize, from % stream.granule == 0,
              !extents.values.contains(where: { $0.key == key && $0.span.contains(from) })
        else { return }
        let size = grown(stream.size, granule: stream.granule)
        let end = min(stream.fileSize, from + size)
        stream.end = max(stream.end, end)
        stream.size = size
        streams[key] = stream
        _ = start(key, range: from..<end, directory: stream.directory, readAhead: true, download: stream.download)
    }

    /// Extent files a previous process left in `directory` (it ended before dropping them).
    private func removeLeftovers(in directory: URL) {
        let path = directory.path(percentEncoded: false)
        guard cleaned.insert(path).inserted else { return }
        let manager = FileManager.default
        let mine = Set(extents.values.map(\.file.lastPathComponent))
        for name in (try? manager.contentsOfDirectory(atPath: path)) ?? []
        where name.hasPrefix(Self.filePrefix) && !mine.contains(name) {
            try? manager.removeItem(at: directory.appending(path: name, directoryHint: .notDirectory))
        }
    }

    private func scheduleSweep() {
        guard configuration.sweepsWhileIdle, sweeper == nil else { return }
        let idle = configuration.idle
        sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: idle)
                guard let self, await self.sweepOnce() else { return }
            }
        }
    }

    /// One idle sweep; false once nothing is left to sweep (the sweeper ends).
    private func sweepOnce() -> Bool {
        expire()
        if extents.isEmpty && streams.isEmpty {
            sweeper = nil
            return false
        }
        return true
    }
}
