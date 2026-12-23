public import Foundation
import Synchronization

/// The lanes a preview needs beyond thumbnails: byte ranges of a file's original (`/download/content`) or of one of its
/// server-derived artifacts (`/preview/derived?kind=`, e.g. the H.264 transcode), and whether such an artifact is
/// ready. The same requests the web console's media renderer makes (web/src/features/files/preview/MediaRenderer.tsx
/// and http.ts `pollDerived`), with the device certificate instead of a cookie. Nothing here writes to disk: playback
/// streams ranges into memory (``MediaRangeReader``).
extension VaultLanes {
    /// Which bytes of a file a media range reads.
    public enum MediaSource: Hashable, Sendable {
        /// The original (`/download/content`, the download lane).
        case original
        /// A derived artifact of `kind` (`/preview/derived`, the preview lane), e.g. `transcode-h264-720`.
        case derived(String)
    }

    /// One answered range.
    public struct MediaChunk: Sendable, Hashable {
        public var data: Data
        /// The whole representation's length (`Content-Range`), when the node said.
        public var total: Int64?
        /// The representation's validator: a change between ranges means the file changed under playback.
        public var etag: String?
        public var contentType: String?

        public init(data: Data, total: Int64?, etag: String?, contentType: String?) {
            self.data = data
            self.total = total
            self.etag = etag
            self.contentType = contentType
        }
    }

    /// `range` of `source`. Always a bounded range and never `If-Range` (a changed file would come back whole, possibly
    /// gigabytes into memory); the caller compares ETags instead (``MediaRangeReader``). A 200 answer (a node that
    /// ignored the range) is accepted only for a range starting at 0 and trimmed to it.
    public func mediaRange(vaultID: Int64, path: String, source: MediaSource, range: ClosedRange<Int64>)
        async throws(TransferError) -> MediaChunk
    {
        var request = URLRequest(url: try mediaURL(vaultID: vaultID, path: path, source: source))
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        let (data, response) = try await send(request)
        monitor?.downloaded(Int64(data.count))
        return try Self.mediaChunk(status: response.statusCode, data: data, range: range,
                                   contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                                   etag: response.value(forHTTPHeaderField: "ETag"),
                                   contentType: response.value(forHTTPHeaderField: "Content-Type"),
                                   retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
    }

    static func mediaChunk(status: Int, data: Data, range: ClosedRange<Int64>, contentRange: String?, etag: String?,
                           contentType: String?, retryAfter: String?) throws(TransferError) -> MediaChunk
    {
        switch status {
        case 206:
            return MediaChunk(data: data, total: DeviceTransferClient.totalLength(contentRange: contentRange),
                              etag: etag, contentType: contentType)
        case 200 where range.lowerBound == 0:
            let wanted = Int(min(Int64(data.count), range.upperBound + 1))
            return MediaChunk(data: Data(data.prefix(wanted)), total: Int64(data.count), etag: etag, contentType: contentType)
        case 200:
            throw .unexpectedAnswer("the node sent the whole file instead of a range")
        case 202:
            throw .status(202, "The node is still preparing this file. Try again shortly.")
        default:
            if let state = DerivedState(status: status, body: data, retryAfter: retryAfter),
               let error = state.failure { throw error }
            throw TransferError.answer(status: status, body: data)
        }
    }

    // MARK: Derived artifacts

    /// What `/preview/derived` says about one artifact of a file.
    public enum DerivedState: Hashable, Sendable {
        /// 200/206: it can be streamed now.
        case ready
        /// 202: the node is making it; ask again after `retryAfter` (seconds) when it said.
        case queued(retryAfter: Int?)
        /// 503 `busy`: too many conversions at once.
        case busy(retryAfter: Int?)
        /// 503 `converter_unavailable`: the optional helper package (`helper`) isn't installed on the node.
        case unavailable(helper: String?)
        /// 422: the converter rejected or couldn't finish this file (not retried until the file changes).
        case failed(reason: String?)
        /// 415: the node can't make this artifact for this file.
        case unsupported

        /// Reads one answer; nil when it isn't one of the route's own (the caller maps the status).
        public init?(status: Int, body: Data, retryAfter: String?) {
            let object = (try? JSONSerialization.jsonObject(with: body.prefix(65536))) as? [String: Any]
            let code = object?["code"] as? String ?? object?["status"] as? String
            let seconds = retryAfter.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            switch status {
            case 200, 206: self = .ready
            case 202: self = .queued(retryAfter: seconds)
            case 503 where code == "converter_unavailable" || code == "unavailable":
                self = .unavailable(helper: object?["helper"] as? String)
            // Not busy: asking again won't get the file from its bucket.
            case 503 where BucketFetchRefusal(code: code, isDirectory: false) != nil: return nil
            case 503, 429: self = .busy(retryAfter: seconds)
            case 422: self = .failed(reason: (object?["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            case 415: self = .unsupported
            default: return nil
            }
        }

        /// A final answer as the error a person reads; nil while the artifact is ready or still coming.
        public var failure: TransferError? {
            switch self {
            case .ready, .queued, .busy: nil
            case .unavailable(let helper):
                .status(503, "This node can't convert files for playback: the optional \(helper ?? "vaulthalla-preview-media") package isn't installed on it.")
            case .failed(let reason):
                .status(422, reason.map { "The node couldn't convert this file: \($0)" } ?? "The node couldn't convert this file.")
            case .unsupported: .status(415, "The node can't convert this file for playback.")
            }
        }

        /// How long to wait before asking again, when the node said.
        public var retryAfter: Duration? {
            switch self {
            case .queued(let seconds), .busy(let seconds): seconds.map { .seconds(max(0, $0)) }
            default: nil
            }
        }
    }

    /// Whether `kind` of `path` is ready, asking for one byte only (`Range: bytes=0-0`), so readiness never downloads
    /// the artifact. Asking is what queues the conversion on the node.
    public func derivedState(vaultID: Int64, path: String, kind: String) async throws(TransferError) -> DerivedState {
        var request = URLRequest(url: try mediaURL(vaultID: vaultID, path: path, source: .derived(kind)))
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (data, response) = try await send(request)
        if let state = DerivedState(status: response.statusCode, body: data,
                                    retryAfter: response.value(forHTTPHeaderField: "Retry-After")) {
            return state
        }
        throw TransferError.answer(status: response.statusCode, body: data)
    }

    private func mediaURL(vaultID: Int64, path: String, source: MediaSource) throws(TransferError) -> URL {
        let base: [URLQueryItem] = [.init(name: "vault_id", value: String(vaultID)), .init(name: "path", value: path)]
        switch source {
        case .original:
            return try url("/download/content", base + [.init(name: "disposition", value: "inline")])
        case .derived(let kind):
            return try url("/preview/derived", base + [.init(name: "kind", value: kind)])
        }
    }
}

extension TransferError {
    /// A preview the node may still produce: it is rendering it (202), busy, or the connection hiccuped. Anything else
    /// (`unsupported`, `failed`, missing, forbidden) is final for this version of the file.
    public var isPreviewPending: Bool {
        if case .status(202, _) = self { return true }
        return isRetryable
    }
}

/// Waits for something the node is still preparing (a derived artifact, a large render), with backoff that honours
/// `Retry-After`. Time passes only through `sleep`, so tests run it instantly; elapsed time is the sum of the waits.
public enum PreviewPoll {
    public enum Step<Value: Sendable>: Sendable {
        case done(Value)
        /// Ask again; `after` is the node's `Retry-After`, when it gave one.
        case wait(after: Duration?)
    }

    public struct Schedule: Sendable, Hashable {
        public var first: Duration
        public var cap: Duration
        /// Give up after waiting this long in all.
        public var limit: Duration

        public init(first: Duration = .seconds(1), cap: Duration = .seconds(10), limit: Duration = .seconds(900)) {
            self.first = first
            self.cap = cap
            self.limit = limit
        }
    }

    /// Runs `attempt` until it is done, a final error, the schedule's limit (``TransferError/timeout`` with the
    /// node's words) or cancellation. `waited` reports the time waited so far before each wait.
    /// Runs on the caller's actor, so the closures may touch its state.
    nonisolated(nonsending) public static func run<Value: Sendable>(
        _ schedule: Schedule = Schedule(),
        sleep: (Duration) async throws -> Void,
        waited: (Duration) -> Void = { _ in },
        attempt: () async throws(TransferError) -> Step<Value>
    ) async throws(TransferError) -> Value {
        var delay = schedule.first
        var elapsed = Duration.zero
        while true {
            if Task.isCancelled { throw .cancelled }
            switch try await attempt() {
            case .done(let value):
                return value
            case .wait(let after):
                let pause = max(after ?? .zero, delay)
                guard elapsed + pause <= schedule.limit else {
                    throw .status(504, "The node is still preparing this file. Try again later.")
                }
                waited(elapsed)
                do {
                    try await sleep(pause)
                } catch {
                    throw .cancelled
                }
                elapsed += pause
                delay = min(schedule.cap, delay * 1.5)
            }
        }
    }
}

/// Streams a remote file's bytes in fixed, aligned blocks for a media player: the length and type from the first
/// block, then any range on demand. Blocks are fetched once even when overlapping requests ask for them together, and
/// the last few are kept (players re-read the header and index). A block whose ETag differs from the first ends the
/// stream (``TransferError/preconditionFailed(currentVersion:)``): the file changed under playback. Nothing touches
/// the disk.
public actor MediaRangeReader {
    public typealias Fetch = @Sendable (ClosedRange<Int64>) async throws(TransferError) -> VaultLanes.MediaChunk

    public let blockSize: Int64
    private let keep: Int
    private let fetch: Fetch
    private var blocks: [(index: Int64, data: Data)] = []
    private var inflight: [Int64: Task<Data, any Error>] = [:]
    private var etag: String?
    public private(set) var length: Int64?
    public private(set) var contentType: String?

    public init(blockSize: Int64 = 2 << 20, keep: Int = 6, fetch: @escaping Fetch) {
        self.blockSize = max(1, blockSize)
        self.keep = max(1, keep)
        self.fetch = fetch
    }

    /// The representation's length and type (fetches the first block once).
    public func info() async throws(TransferError) -> (length: Int64, contentType: String?) {
        if let length { return (length, contentType) }
        _ = try await block(0)
        guard let length else { throw .unexpectedAnswer("the media length") }
        return (length, contentType)
    }

    /// Hands `offset...end` (to the end when nil) to `deliver` in order, a block at a time, until done or cancelled.
    public func read(from offset: Int64, through end: Int64?, deliver: @Sendable (Data) -> Void)
        async throws(TransferError)
    {
        let length = try await info().length
        let last = min(end ?? length - 1, length - 1)
        var position = max(0, offset)
        while position <= last {
            if Task.isCancelled { throw .cancelled }
            let index = position / blockSize
            let data = try await block(index)
            let start = Int(position - index * blockSize)
            let stop = Int(min(last - index * blockSize + 1, Int64(data.count)))
            guard start < stop else { throw .unexpectedAnswer("a short media range") }
            deliver(data.subdata(in: start..<stop))
            position += Int64(stop - start)
        }
    }

    private func block(_ index: Int64) async throws(TransferError) -> Data {
        if let hit = blocks.firstIndex(where: { $0.index == index }) {
            let found = blocks.remove(at: hit)
            blocks.append(found)
            return found.data
        }
        let task: Task<Data, any Error>
        if let running = inflight[index] {
            task = running
        } else {
            task = Task { try await self.load(index) }
            inflight[index] = task
        }
        do {
            let data = try await task.value
            inflight[index] = nil
            return data
        } catch {
            inflight[index] = nil
            throw (error as? TransferError) ?? .cancelled
        }
    }

    private func load(_ index: Int64) async throws(TransferError) -> Data {
        let lower = index * blockSize
        var upper = lower + blockSize - 1
        if let length {
            guard lower < length else { throw .unexpectedAnswer("a range past the end of the media") }
            upper = min(upper, length - 1)
        }
        let chunk: VaultLanes.MediaChunk
        do {
            chunk = try await fetch(lower...upper)
        } catch where error.isRetryable && !Task.isCancelled {
            // One immediate second try: a dropped connection may already be rerouted by the lanes.
            chunk = try await fetch(lower...upper)
        }
        if let etag, let other = chunk.etag, other != etag { throw .preconditionFailed(currentVersion: other) }
        if etag == nil { etag = chunk.etag }
        if length == nil {
            guard let total = chunk.total, total > 0 else { throw .unexpectedAnswer("the media length") }
            length = total
            contentType = chunk.contentType
        }
        guard !chunk.data.isEmpty else { throw .unexpectedAnswer("an empty media range") }
        // Zero-based, whatever slice the fetch handed back.
        let data = chunk.data.startIndex == 0 ? chunk.data : Data(chunk.data)
        blocks.append((index, data))
        if blocks.count > keep { blocks.removeFirst(blocks.count - keep) }
        return data
    }
}
