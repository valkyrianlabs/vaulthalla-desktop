import AVFoundation
import Foundation
import Synchronization
import UniformTypeIdentifiers
import VHTransport

/// Feeds an `AVURLAsset` from the node's lanes: AVFoundation can't present this Mac's device certificate, so the asset
/// gets a private `vhmedia:` URL and every byte range it asks for is read through ``MediaRangeReader`` (authenticated
/// lane requests, aligned blocks in memory). Nothing is written to disk, and a request AVFoundation cancels stops
/// fetching.
nonisolated final class MediaStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "vhmedia"

    let url: URL
    let queue = DispatchQueue(label: "sh.vaulthalla.media-loader")
    private let reader: MediaRangeReader
    /// The UTI AVFoundation is told (the file's own type; MPEG-4 for the node's transcode).
    private let contentType: String
    private let tasks = Mutex<[ObjectIdentifier: Task<Void, Never>]>([:])
    private let failure = Mutex<TransferError?>(nil)

    /// The last lane failure (not a cancellation): a playback failure with one is the connection or the node, not the
    /// codec, so it is shown as is instead of falling back to the transcode.
    var lastError: TransferError? { failure.withLock { $0 } }

    init(name: String, contentType: String, fetch: @escaping MediaRangeReader.Fetch) {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "stream"
        // The name keeps its extension; the UUID keeps two streams of the same name apart.
        components.path = "/\(UUID().uuidString)/\(name)"
        url = components.url ?? URL(string: "\(Self.scheme)://stream/\(UUID().uuidString)")!
        self.contentType = contentType
        reader = MediaRangeReader(fetch: fetch)
    }

    /// The UTI for a file of `name` and `mimeType`.
    static func contentType(name: String, mimeType: String?) -> String {
        if let mimeType, let type = UTType(mimeType: mimeType), type.conforms(to: .audiovisualContent) {
            return type.identifier
        }
        let ext = (name as NSString).pathExtension
        return UTType(filenameExtension: ext)?.identifier ?? UTType.mpeg4Movie.identifier
    }

    func cancelAll() {
        let running = tasks.withLock { tasks in
            defer { tasks.removeAll() }
            return Array(tasks.values)
        }
        for task in running { task.cancel() }
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.scheme else { return false }
        let request = LoadingRequest(loadingRequest)
        let id = ObjectIdentifier(loadingRequest)
        let reader = reader
        let contentType = contentType
        let task = Task { [weak self] in
            do throws(TransferError) {
                if let info = request.value.contentInformationRequest {
                    let length = try await reader.info().length
                    info.contentType = contentType
                    info.contentLength = length
                    info.isByteRangeAccessSupported = true
                }
                if let data = request.value.dataRequest {
                    let start = data.requestedOffset
                    let end: Int64? = data.requestsAllDataToEndOfResource
                        ? nil : start + Int64(data.requestedLength) - 1
                    try await reader.read(from: start, through: end) { bytes in request.value.dataRequest?.respond(with: bytes) }
                }
                request.value.finishLoading()
            } catch {
                if case .cancelled = error {} else {
                    self?.failure.withLock { $0 = error }
                    request.value.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable,
                                                              userInfo: [NSLocalizedDescriptionKey: error.message]))
                }
            }
            _ = self?.tasks.withLock { $0.removeValue(forKey: id) }
        }
        tasks.withLock { $0[id] = task }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.withLock { $0.removeValue(forKey: ObjectIdentifier(loadingRequest)) }?.cancel()
    }
}

/// A loading request crossing into the fetch task: AVFoundation lets its responses come from any thread.
private nonisolated struct LoadingRequest: @unchecked Sendable {
    let value: AVAssetResourceLoadingRequest
    init(_ value: AVAssetResourceLoadingRequest) { self.value = value }
}
