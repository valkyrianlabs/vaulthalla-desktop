public import Foundation

/// Files that are only in the vault's buckets (the server's design/storage/several-buckets.md §5: it can free a file's
/// copy on its own disk). The server checks a file as a whole, so it downloads all of it from a bucket before it sends
/// the first byte: that can take hours, longer than any request stays open. The download on the server goes on when the
/// request that started it ends, so waiting is asking again (the console's onServer.ts).
extension VaultLanes {
    /// `X-Vaulthalla-On-Server` of a HEAD: whether the bytes come at once.
    public enum ServerPresence: String, Sendable, Hashable {
        case here = "yes"
        /// The server is downloading it now.
        case arriving
        case absent = "no"
    }

    /// Whether the server's own disk has the file, or every file of the folder. nil: it doesn't say (an older server).
    /// Asks no bucket and starts nothing.
    public func presence(vaultID: Int64, path: String, isDirectory: Bool = false) async throws(TransferError)
        -> ServerPresence?
    {
        var request = URLRequest(url: try contentURL(vaultID: vaultID, path: path, isDirectory: isDirectory))
        request.httpMethod = "HEAD"
        let (_, response) = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            // A HEAD's answer has no body, so the status has to do. Neither means anything else on this route.
            switch response.statusCode {
            case 409: throw .bucketFetch(isDirectory ? .archivedInside : .archived)
            case 507: throw .bucketFetch(.noSpace)
            default: throw TransferError.answer(status: response.statusCode, body: Data(), isDirectory: isDirectory)
            }
        }
        return response.value(forHTTPHeaderField: "X-Vaulthalla-On-Server").flatMap(ServerPresence.init)
    }

    /// Returns once the server's disk has the file, however long its download from a bucket takes; false when there was
    /// nothing to wait for. Starts the download when none runs. `waits` is called before the first wait. Throws the
    /// server's reason when it won't or can't, and ``TransferError/connection(_:)`` when it stays out of reach, so the
    /// caller can go on over another route.
    @discardableResult
    public func waitUntilOnServer(vaultID: Int64, path: String, waits: @Sendable () -> Void = {})
        async throws(TransferError) -> Bool
    {
        var state = try await presence(vaultID: vaultID, path: path)
        guard let first = state, first != .here else { return false }
        waits()
        var starts = 0
        var lost = 0
        while let now = state, now != .here {
            do throws(TransferError) {
                if now == .absent {
                    guard starts < Self.mostStarts else { throw .bucketFetch(.failed) }
                    starts += 1
                    if try await firstByte(vaultID: vaultID, path: path) { return true }
                }
                try await pause(Self.askAgainAfter)
                state = try await presence(vaultID: vaultID, path: path)
                lost = 0
            } catch {
                // No answer says nothing about the server's download. A server that stays silent is out of reach as well.
                switch error {
                case .timeout, .connection:
                    guard lost < Self.mostLost else {
                        if case .timeout = error { throw .connection("no answer") }
                        throw error
                    }
                    lost += 1
                default: throw error
                }
                state = .arriving
            }
        }
        return true
    }

    static let askAgainAfter: Duration = .seconds(3)
    /// Downloads started before giving up: one that ends without the file failed.
    static let mostStarts = 4
    /// Connection failures and unanswered questions in a row. A HEAD is answered at once, so silence isn't the download.
    static let mostLost = 5

    /// Asks for one byte, which starts the server's download. True once the server sent it, false when it didn't in
    /// the request's time.
    private func firstByte(vaultID: Int64, path: String) async throws(TransferError) -> Bool {
        var request = URLRequest(url: try contentURL(vaultID: vaultID, path: path, isDirectory: false))
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        do throws(TransferError) {
            let (data, response) = try await send(request)
            switch response.statusCode {
            case 200..<300, 416: return true
            default: throw TransferError.answer(status: response.statusCode, body: data)
            }
        } catch .timeout {
            return false
        }
    }

    /// Runs `body`, which reads the file. When the server didn't answer in time because it is still downloading the
    /// file, waits for that and runs `body` once more.
    func onceOnServer<T>(vaultID: Int64, path: String, _ body: () async throws(TransferError) -> T)
        async throws(TransferError) -> T
    {
        do throws(TransferError) {
            return try await body()
        } catch .timeout where features.bucketFetch {
            guard try await waitUntilOnServer(vaultID: vaultID, path: path) else { throw .timeout }
            return try await body()
        }
    }

    private func contentURL(vaultID: Int64, path: String, isDirectory: Bool) throws(TransferError) -> URL {
        try url(isDirectory ? "/download" : "/download/content", [
            .init(name: "vault_id", value: String(vaultID)), .init(name: "path", value: path),
            .init(name: "disposition", value: "attachment"),
        ])
    }

    private func pause(_ duration: Duration) async throws(TransferError) {
        do { try await sleep(duration) } catch { throw .cancelled }
    }
}

/// Why the server won't get a file from the vault's buckets. Trying again soon helps with none of them.
public enum BucketFetchRefusal: Hashable, Sendable {
    /// `content_archived`: only archived copies are left, and nothing restores one by itself.
    case archived
    /// The same for a folder: one such file would break its archive off in the middle.
    case archivedInside
    /// `fetch_no_space`.
    case noSpace
    /// `fetch_budget`: the vault's limit on cost or requests.
    case budget
    /// The server tried and doesn't have it.
    case failed

    /// The code of a `/download` or `/preview` answer; nil for any other.
    init?(code: String?, isDirectory: Bool) {
        switch code {
        case "content_archived": self = isDirectory ? .archivedInside : .archived
        case "fetch_no_space": self = .noSpace
        case "fetch_budget": self = .budget
        default: return nil
        }
    }

    public var message: String {
        switch self {
        case .archived:
            "This file is archived in cloud storage. It can be read once it is restored on the server (vh fs restore), which takes hours."
        case .archivedInside:
            "This folder holds files that are archived in cloud storage. They have to be restored on the server first (vh fs restore), which takes hours."
        case .noSpace:
            "This file is only in the vault's buckets, and the server's disk has no room for it. Free some space on the server, then try again."
        case .budget:
            "This file is only in the vault's buckets, and the vault's cost limit stopped the server from downloading it."
        case .failed:
            "The server couldn't download this file from its bucket. Try again later."
        }
    }
}
