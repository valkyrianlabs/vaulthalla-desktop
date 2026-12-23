public import Foundation
public import VHReplica
public import VHTransport

/// Finder's thumbnails of files that are only on the node (`NSFileProviderThumbnailing`), from the node's own renders,
/// asked the way Desktop's Files tab and the web console ask (App/Vaulthalla/Features/Files/ThumbnailStore.swift):
/// readiness first through `/preview/batch` (at most ``Configuration/batchSize`` files a request), then the image from
/// `/preview?size=`, through the same client (``VaultLanes/thumbnailStatus(vaultID:items:size:)``,
/// ``VaultLanes/thumbnail(vaultID:path:size:)``). The original is never downloaded, by this Mac or by the server: an
/// image is asked for only when the node has it `ready` (or says nothing), and at the size it has. Any other size is a new render, for
/// which a server that keeps a file only in a bucket would first download all of it.
///
/// - **Pending renders:** a file the node is still rendering (`queued`, or a 202 for the image) is asked again a few
///   times with backoff (``Configuration/pendingDelays``): the system caches what it gets until the file's content
///   version changes, so a freshly added file shouldn't be answered "no thumbnail" while its render is seconds away.
/// - **No thumbnail is never an error:** `missing`, `unsupported`, `failed`, an unreachable node, a refusal, a pending
///   render that never finished: each is answered with nil data, so Finder keeps the file's icon and shows no alert.
/// - **Bounded:** at most ``Configuration/maxConcurrentImages`` image requests at once.
/// - **Cancellation:** a cancelled task stops asking at once; files not answered by then get no call (the system's
///   completion handler carries the cancellation for them).
///
/// No image cache of its own: the system keeps the thumbnails it is given (until the content version changes), and the
/// node keeps its renders.
public struct ThumbnailFetcher: Sendable {
    public struct Configuration: Sendable {
        /// Files per `/preview/batch` request (the node takes up to 200; the Files tab sends 100).
        public var batchSize = 100
        /// Image requests in flight at once.
        public var maxConcurrentImages = 4
        /// The waits before asking again about renders still pending; one more ask after each.
        public var pendingDelays: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)]

        public init() {}
    }

    /// One file: `key` names it in the answers, `path` is its vault path.
    public struct File: Sendable, Hashable {
        public var key: String
        public var path: String

        public init(key: String, path: String) {
            self.key = key
            self.path = path
        }
    }

    /// What one image request answered.
    public enum Image: Sendable, Hashable {
        case data(Data)
        /// The node is still making it (202): ask again later.
        case pending
        /// None, now or later.
        case none
    }

    public typealias StatusCall = @Sendable ([VaultLanes.ThumbnailItem], Int) async throws(FinderError)
        -> [String: VaultLanes.ThumbnailAnswer]
    public typealias ImageCall = @Sendable (String, Int) async throws(FinderError) -> Image

    public let configuration: Configuration
    private let status: StatusCall
    private let image: ImageCall
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(configuration: Configuration = Configuration(), status: @escaping StatusCall,
                image: @escaping ImageCall,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.configuration = configuration
        self.status = status
        self.image = image
        self.sleep = sleep
    }

    /// Thumbnails of `files`, `size` px on the long side (one of `PreviewContract.thumbnailSizes`): one call of `each` per
    /// file (nil when there is none), unless the task is cancelled first.
    public func fetch(_ files: [File], size: Int, each: @escaping @Sendable (String, Data?) -> Void) async {
        var waiting = files
        var attempt = 0
        while !waiting.isEmpty, !Task.isCancelled {
            var pending: [File] = []
            var ready: [(file: File, size: Int)] = []
            for start in stride(from: 0, to: waiting.count, by: max(1, configuration.batchSize)) {
                if Task.isCancelled { return }
                let batch = Array(waiting[start..<min(start + max(1, configuration.batchSize), waiting.count)])
                let statuses: [String: VaultLanes.ThumbnailAnswer]
                do throws(FinderError) {
                    statuses = try await status(batch.map { .init(key: $0.key, path: $0.path) }, size)
                } catch {
                    if Task.isCancelled { return }
                    for file in batch { each(file.key, nil) }
                    continue
                }
                for file in batch {
                    // No answer at all, as an older node might do: the image request answers for itself.
                    let answer = statuses[file.key] ?? .init(.ready)
                    switch answer.status {
                    case .ready: ready.append((file, answer.size ?? size))
                    case .queued: pending.append(file)
                    case .missing, .unsupported, .failed, .error: each(file.key, nil)
                    }
                }
            }
            pending += await images(ready, each: each)
            if Task.isCancelled { return }
            guard !pending.isEmpty else { return }
            guard attempt < configuration.pendingDelays.count else {
                for file in pending { each(file.key, nil) }
                return
            }
            do {
                try await sleep(configuration.pendingDelays[attempt])
            } catch {
                return  // cancelled
            }
            attempt += 1
            waiting = pending
        }
    }

    /// Fetches the images of `files`, at most ``Configuration/maxConcurrentImages`` at once; returns the ones the node
    /// is still making.
    private func images(_ files: [(file: File, size: Int)], each: @escaping @Sendable (String, Data?) -> Void) async -> [File] {
        let image = image
        let limit = max(1, configuration.maxConcurrentImages)
        return await withTaskGroup(of: File?.self) { group in
            var pending: [File] = []
            var next = files.makeIterator()
            func start(_ file: File, size: Int) {
                group.addTask {
                    if Task.isCancelled { return nil }
                    let answer: Image
                    do throws(FinderError) {
                        answer = try await image(file.path, size)
                    } catch {
                        if Task.isCancelled { return nil }
                        answer = .none
                    }
                    switch answer {
                    case .data(let data):
                        each(file.key, data)
                    case .none:
                        each(file.key, nil)
                    case .pending:
                        return file
                    }
                    return nil
                }
            }
            for _ in 0..<limit {
                guard let file = next.next() else { break }
                start(file.file, size: file.size)
            }
            while let done = await group.next() {
                if let done { pending.append(done) }
                if !Task.isCancelled, let file = next.next() { start(file.file, size: file.size) }
            }
            return pending
        }
    }
}
