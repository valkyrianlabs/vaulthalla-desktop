import CryptoKit
public import Foundation
import OSLog
import VLVaultfmt

// Sealed bytes arrive from the engine in order. Small objects are signed and sent in one PUT.
// Multipart uploads keep only the buffers in flight and the metadata needed to finish or abort.

extension S3Store {
    /// How content objects above the threshold go up. The defaults are the app's; tests lower the sizes.
    public struct Multipart: Sendable, Equatable {
        /// Sealed objects larger than this go up in parts; at or below it, in one PUT exactly as before.
        public var threshold: UInt64 = 64 << 20
        /// A fixed part size (tests); nil: `vl_vaultfmt_part_size` of the object's size (5 MiB up to 48.8 GiB, then
        /// whatever keeps the count at 10,000), the same rule vaulthalla-server uploads by.
        public var partSize: UInt64?
        /// Parts in flight at once.
        public var concurrency = 4
        /// Tries of each request that may be repeated (a part, the creation, the abort, the HEAD).
        public var attempts = 4
        /// The wait before the second try, doubled before each later one.
        public var retryDelay: TimeInterval = 2
        /// How old a recorded upload must be before an open aborts it.
        public var staleAge: TimeInterval = 24 * 3600

        public init() {}
    }

    /// S3's limits (Backblaze B2's S3 API and R2 have the same): parts of 5 MiB to 5 GiB but the last, 10,000 of them.
    static let maxPartSize: UInt64 = 5 << 30
    static let maxParts: UInt64 = 10_000

    func partSize(for size: UInt64) -> UInt64 { multipart.partSize ?? vl_vaultfmt_part_size(size) }

    // MARK: one upload

    final class Upload: ContentUpload, @unchecked Sendable {
        private struct Run {
            let journal: MultipartJournal
            let record: MultipartJournal.Record
            let partSize: Int
            let parts: PartQueue
            let began: Date
        }

        private let store: S3Store
        private let key: String
        private let expected: UInt64?
        private var buffer = Data()
        private var sealedDigest = SHA256()
        private var size: UInt64 = 0
        private var run: Run?
        private var ended = false

        init(store: S3Store, key: String, expected: UInt64?) {
            self.store = store
            self.key = key
            self.expected = expected
        }

        deinit { abort() }

        func write(_ bytes: UnsafeRawBufferPointer) throws(StoreError) {
            guard !ended else { throw .failed("the upload is closed") }
            do throws(StoreError) {
                let nextSize = size + UInt64(bytes.count)
                guard nextSize <= S3Store.maxObject else { throw .failed("a file over 5.5 TB can't be sent") }
                if let expected, nextSize > expected { throw .failed("the sealed stream exceeded its declared length") }
                if store.immutableContent { sealedDigest.update(bufferPointer: bytes) }
                size = nextSize
                if run == nil, (expected ?? size) > store.multipart.threshold {
                    let prefix = buffer
                    buffer = Data()
                    let started = try startMultipart(for: expected ?? S3Store.maxObject)
                    run = started
                    if !prefix.isEmpty {
                        try prefix.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws(StoreError) in
                            try appendParts(bytes, to: started)
                        }
                    }
                }
                if let run {
                    try appendParts(bytes, to: run)
                } else {
                    buffer.append(contentsOf: bytes)
                }
            } catch {
                abort()
                throw error
            }
        }

        func finish() throws(StoreError) -> StoredObject {
            guard !ended else { throw .failed("the upload is closed") }
            defer { abort() }
            do throws(StoreError) {
                return try install()
            } catch .preconditionFailed where store.immutableContent {
                // A retry may find the generation a previous attempt installed. Check all sealed
                // bytes in bounded ranges. A provider ETag alone cannot prove they match.
                var digest = SHA256()
                var at: UInt64 = 0
                guard size > 0 else { throw .preconditionFailed }
                while at < size {
                    let length = min(1 << 20, size - at)
                    let part = try store.getRange(key, versionID: nil, offset: at, length: length)
                    guard part.total == size, part.bytes.count == length else { throw .preconditionFailed }
                    digest.update(data: part.bytes)
                    at += length
                }
                guard digest.finalize() == sealedDigest.finalize() else { throw .preconditionFailed }
                return try store.head(key)
            }
        }

        private func install() throws(StoreError) -> StoredObject {
            if let expected, size != expected { throw .failed("the sealed stream ended before its declared length") }
            guard let run else {
                let (body, r) = try store.send(
                    Call(method: "PUT", key: key, headers: store.immutableContent ? [("if-none-match", "*")] : [],
                         payloadHash: SigV4.sha256Hex(buffer), write: true, content: true),
                    body: .data(buffer))
                try store.expect(body, r, write: true)
                return S3Store.object(r)
            }

            if !buffer.isEmpty { try sendPart(run) }
            let etags = try run.parts.result()
            let partsDone = Date()
            // Completion isn't automatically repeated if its answer is lost. Abort in that case is safe:
            // the provider can't abort an upload that completed.
            let stored = try store.complete(key: key, uploadID: run.record.uploadID, etags: etags)
            run.journal.remove(run.record)
            self.run = nil
            let completionDone = Date()
            let result = try store.verify(key: key, completed: stored, size: size)
            store.stats.finished(parts: partsDone.timeIntervalSince(run.began),
                                 completion: completionDone.timeIntervalSince(partsDone),
                                 check: Date().timeIntervalSince(completionDone),
                                 completionNamedVersion: stored.versionID != nil)
            Self.logCompletion(etags.count, from: run.began, partsDone: partsDone, finished: completionDone)
            return result
        }

        func abort() {
            ended = true
            buffer = Data()
            guard let run else { return }
            self.run = nil
            run.parts.waitUntilIdle()
            store.abortUpload(key: key, uploadID: run.record.uploadID, journal: run.journal)
        }

        private func startMultipart(for length: UInt64) throws(StoreError) -> Run {
            let partSize = store.partSize(for: length)
            guard partSize > 0, partSize <= S3Store.maxPartSize,
                  expected == nil || (length + partSize - 1) / partSize <= S3Store.maxParts else {
                throw .failed("a file of this size can't be sent in parts")
            }
            let id = try store.createUpload(key: key)
            let journal = MultipartJournal(directory: store.scratch)
            let record = MultipartJournal.Record(key: key, uploadID: id, started: store.now().timeIntervalSince1970)
            guard journal.add(record) else {
                store.abortUpload(key: key, uploadID: id, journal: journal)
                throw .failed("the upload's record can't be written on this Mac")
            }

            // Large objects require wider parts. Send one at a time when a part itself exceeds the buffer budget.
            let limit = max(1, min(store.multipart.concurrency, Int((64 << 20) / partSize)))
            return Run(journal: journal, record: record, partSize: Int(partSize),
                       parts: PartQueue(limit: limit), began: Date())
        }

        private func appendParts(_ bytes: UnsafeRawBufferPointer, to run: Run) throws(StoreError) {
            var offset = 0
            while offset < bytes.count {
                if buffer.isEmpty {
                    try run.parts.waitForCapacity()
                    if expected != nil { buffer.reserveCapacity(run.partSize) }
                }
                let length = min(run.partSize - buffer.count, bytes.count - offset)
                buffer.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[offset ..< offset + length]))
                offset += length
                store.stats.held(buffer.count)
                if buffer.count == run.partSize { try sendPart(run) }
            }
        }

        private func sendPart(_ run: Run) throws(StoreError) {
            let index = try run.parts.reservePart()
            let part = buffer
            buffer = Data()
            let store = self.store
            let key = self.key
            let id = run.record.uploadID
            let queue = run.parts
            // URLSession and credential callbacks must progress even if the caller is on a constrained queue.
            let worker = Thread {
                do throws(StoreError) {
                    queue.done(index, .success(try store.uploadPart(key: key, uploadID: id, number: index + 1, part)))
                } catch {
                    queue.done(index, .failure(error))
                }
            }
            worker.name = "sh.vaulthalla.vault.s3.part"
            worker.qualityOfService = .utility
            worker.start()
        }

        private static func logCompletion(_ count: Int, from began: Date, partsDone: Date, finished: Date) {
            let sending = Int(partsDone.timeIntervalSince(began))
            let completing = finished.timeIntervalSince(partsDone)
            S3Store.multipartLog.info("an upload of \(count, privacy: .public) parts: sent in \(sending, privacy: .public) s, completed in \(completing, format: .fixed(precision: 1), privacy: .public) s")
        }
    }

    private func createUpload(key: String) throws(StoreError) -> String {
        // An upload whose creation answer was lost holds no part.
        let (data, r) = try attempt(Call(method: "POST", key: key, query: [("uploads", "")]))
        guard (200 ..< 300).contains(r.statusCode) else { throw .failed(Self.failure(data, r)) }
        guard let id = XMLRecords.parse(data, records: []).top["UploadId"], !id.isEmpty else {
            throw .failed("the storage provider started an upload without naming it")
        }
        return id
    }

    private func uploadPart(key: String, uploadID: String, number: Int, _ part: Data) throws(StoreError) -> String {
        let call = Call(method: "PUT", key: key, query: [("partNumber", "\(number)"), ("uploadId", uploadID)],
                        payloadHash: SigV4.sha256Hex(part), write: true, content: true)
        let (data, r) = try attempt(call, body: .data(part))
        guard (200 ..< 300).contains(r.statusCode) else { throw .failed(Self.failure(data, r)) }
        guard let etag = r.value(forHTTPHeaderField: "ETag"), !etag.isEmpty else {
            throw .failed("the storage provider took a part without naming it")
        }
        stats.partSent()
        return etag
    }

    private func complete(key: String, uploadID: String, etags: [String]) throws(StoreError) -> StoredObject {
        var xml = "<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
        for (i, etag) in etags.enumerated() {
            xml += "<Part><PartNumber>\(i + 1)</PartNumber><ETag>\(Self.escaped(etag))</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        let body = Data(xml.utf8)
        var headers = [("content-type", "application/xml")]
        if immutableContent { headers.append(("if-none-match", "*")) }
        let call = Call(method: "POST", key: key, query: [("uploadId", uploadID)], headers: headers,
                        payloadHash: SigV4.sha256Hex(body), write: true, content: true)
        // Sent again only after a refusal, and only with another key: a refused request was never carried out. Any
        // failure in transit is "outcome unknown" (send) and isn't repeated.
        var (data, r, used) = try exchange(call, body: .data(body))
        if r.statusCode == 401 || r.statusCode == 403, waitForAnotherKey(than: used) {
            (data, r, used) = try exchange(call, body: .data(body))
        }
        switch r.statusCode {
        case 200 ..< 300:
            let answer = XMLRecords.parse(data, records: [])
            // S3 may answer 200 and then report a failure in the body: whether the object exists isn't known.
            guard answer.top["Code"] == nil, let etag = answer.top["ETag"], !etag.isEmpty else {
                throw .outcomeUnknown("the storage provider's answer to the upload's completion carried no object")
            }
            return StoredObject(etag: Self.quoted(etag), versionID: r.value(forHTTPHeaderField: "x-amz-version-id"))
        case 412: throw .preconditionFailed
        case 500...: throw .outcomeUnknown(Self.failure(data, r))
        default: throw .failed(Self.failure(data, r))  // refused (InvalidPart, EntityTooSmall, NoSuchUpload...): not done
        }
    }

    /// The completed object is what was sent: its size, and the ETag and version the completion answered. A completion
    /// that named no version takes the HEAD's when the ETag (the digest of this upload's parts) is the completion's.
    private func verify(key: String, completed: StoredObject, size: UInt64) throws(StoreError) -> StoredObject {
        let query = completed.versionID.map { [("versionId", $0)] } ?? []
        let (data, r): (Data, HTTPURLResponse)
        do throws(StoreError) {
            (data, r) = try attempt(Call(method: "HEAD", key: key, query: query))
        } catch {
            throw .outcomeUnknown("the uploaded file couldn't be checked: \(Self.message(error))")
        }
        guard (200 ..< 300).contains(r.statusCode) else {
            throw .outcomeUnknown("the uploaded file couldn't be checked: \(Self.failure(data, r))")
        }
        let length = r.value(forHTTPHeaderField: "Content-Length").flatMap { UInt64($0) }
        let etag = r.value(forHTTPHeaderField: "ETag")
        let version = r.value(forHTTPHeaderField: "x-amz-version-id")
        let sameETag = etag.map { Self.unquoted($0) == Self.unquoted(completed.etag ?? "") }
        guard length == size, sameETag != false,
              completed.versionID == nil || version == nil || version == completed.versionID else {
            Self.multipartLog.error("a completed upload isn't what was sent (size \(length.map(String.init) ?? "-", privacy: .public))")
            throw .failed("the uploaded file isn't what this Mac sent")
        }
        return StoredObject(etag: completed.etag, versionID: completed.versionID ?? (sameETag == true ? version : nil))
    }

    static func quoted(_ etag: String) -> String { etag.hasPrefix("\"") ? etag : "\"\(etag)\"" }
    static func unquoted(_ etag: String) -> String { etag.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }

    /// Aborts `uploadID` (best effort) and forgets its record once the provider has no such upload any more.
    func abortUpload(key: String, uploadID: String, journal: MultipartJournal) {
        do throws(StoreError) {
            let (data, r) = try attempt(Call(method: "DELETE", key: key, query: [("uploadId", uploadID)], write: true))
            if (200 ..< 300).contains(r.statusCode) || r.statusCode == 404 {
                journal.remove(uploadID: uploadID)
            } else {
                Self.multipartLog.error("an upload couldn't be aborted: \(Self.failure(data, r), privacy: .public)")
            }
        } catch {
            Self.multipartLog.error("an upload couldn't be aborted: \(Self.message(error), privacy: .public)")
        }
    }

    // MARK: retries

    /// `call`, tried up to `Multipart.attempts` times while the failure says nothing that matters landed or the provider
    /// asks for another try: a transport failure or a bound, a 5xx, S3's RequestTimeout, BadDigest,
    /// XAmzContentSHA256Mismatch, SlowDown, or a 401/403 once another key is in force (a renewal; the refused key is
    /// never sent again). The last answer is returned for the caller to read, or the last failure thrown. Only for
    /// requests that may be repeated: a part (the same number again replaces it), the creation, the abort, a HEAD.
    func attempt(_ call: Call, body: Body = .none) throws(StoreError) -> (Data, HTTPURLResponse) {
        var last: Result<(Data, HTTPURLResponse), StoreError> = .failure(.failed("the storage request wasn't sent"))
        var refused: String?
        for i in 0 ..< max(1, multipart.attempts) {
            if i > 0 { Thread.sleep(forTimeInterval: multipart.retryDelay * Double(1 << (i - 1))) }
            if let refused, (currentKeyID() ?? refused) == refused { continue }  // no other key yet
            let data: Data, r: HTTPURLResponse, used: String
            do {
                (data, r, used) = try exchange(call, body: body)
            } catch {
                last = .failure(error)
                continue
            }
            last = .success((data, r))
            switch r.statusCode {
            case 200 ..< 300: return (data, r)
            case 401, 403: refused = used
            case 500...: continue
            case 400 where Self.retryable.contains(XMLRecords.parse(data, records: []).top["Code"] ?? ""): continue
            default: return (data, r)
            }
        }
        return try last.get()
    }

    static let retryable: Set<String> = ["RequestTimeout", "BadDigest", "XAmzContentSHA256Mismatch", "SlowDown", "InternalError"]

    /// Waits as `attempt` does for a key other than `used` to be in force.
    private func waitForAnotherKey(than used: String) -> Bool {
        for i in 0 ..< max(1, multipart.attempts - 1) {
            Thread.sleep(forTimeInterval: multipart.retryDelay * Double(1 << i))
            if let key = currentKeyID(), key != used { return true }
        }
        return false
    }

    static func message(_ e: StoreError) -> String {
        switch e {
        case .failed(let m), .outcomeUnknown(let m): m
        case .notFound: "not found"
        case .preconditionFailed: "a precondition failed"
        case .conditionsUnsupported: "conditions unsupported"
        }
    }

    static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static let multipartLog = Logger(subsystem: "sh.vaulthalla.app", category: "vault.s3.multipart")

    // MARK: uploads left behind

    /// Aborts the uploads this installation recorded for this vault's bucket that are still open at the provider and
    /// at least `Multipart.staleAge` old by both this Mac's record and the provider's `Initiated`. An upload this Mac
    /// didn't record (another writer's, or anything else in the bucket) is never touched; a completed object never is
    /// (only open uploads are listed, and an abort can't remove an object). Records of uploads the provider no longer
    /// lists are forgotten.
    public func cleanUpAbandonedUploads() {
        let journal = MultipartJournal(directory: scratch)
        let records = journal.records()
        guard !records.isEmpty else { return }
        let t = now().timeIntervalSince1970
        let stale = records.filter { t - $0.started >= multipart.staleAge }
        guard !stale.isEmpty else { return }
        let open: [OpenUpload]
        do throws(StoreError) { open = try listUploads(prefix: immutableContent ? "objects/" : "o/") } catch {
            Self.multipartLog.info("open uploads couldn't be listed: \(Self.message(error), privacy: .public)")
            return
        }
        for record in stale {
            guard let listed = open.first(where: { $0.uploadID == record.uploadID }) else {
                journal.remove(record)  // completed or aborted: nothing to do
                continue
            }
            guard listed.key == record.key, listed.initiated.map({ t - $0 >= multipart.staleAge }) ?? true else { continue }
            abortUpload(key: record.key, uploadID: record.uploadID, journal: journal)
        }
    }

    struct OpenUpload: Sendable, Equatable {
        var key: String
        var uploadID: String
        /// Unix seconds (nil when the provider's time didn't parse).
        var initiated: Double?
    }

    /// ListMultipartUploads under `prefix`, every page.
    func listUploads(prefix: String) throws(StoreError) -> [OpenUpload] {
        var out: [OpenUpload] = []
        var marker: (key: String, upload: String?)?
        repeat {
            var query = [("uploads", ""), ("prefix", prefix)]
            if let marker {
                query.append(("key-marker", marker.key))
                if let u = marker.upload { query.append(("upload-id-marker", u)) }
            }
            let (data, r) = try send(Call(method: "GET", query: query))
            try expect(data, r, write: false)
            let page = XMLRecords.parse(data, records: ["Upload"])
            for u in page.records {
                guard let key = u.fields["Key"], let id = u.fields["UploadId"] else { continue }
                let initiated = u.fields["Initiated"].flatMap { t in
                    (try? Date(t, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                        ?? (try? Date(t, strategy: .iso8601))
                }
                out.append(OpenUpload(key: key, uploadID: id, initiated: initiated?.timeIntervalSince1970))
            }
            if page.top["IsTruncated"] == "true", let next = page.top["NextKeyMarker"] {
                marker = (next, page.top["NextUploadIdMarker"])
            } else {
                marker = nil
            }
        } while marker != nil
        return out
    }
}

/// Backpressure and completion order for one upload. The producer is single-threaded.
final class PartQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private let limit: Int
    private var active = 0
    private var etags: [String?] = []
    private var failure: StoreError?

    init(limit: Int) { self.limit = limit }

    func waitForCapacity() throws(StoreError) {
        condition.lock()
        defer { condition.unlock() }
        while failure == nil, active >= limit { condition.wait() }
        if let failure { throw .failed(S3Store.message(failure)) }
    }

    func reservePart() throws(StoreError) -> Int {
        condition.lock()
        defer { condition.unlock() }
        if let failure { throw .failed(S3Store.message(failure)) }
        guard etags.count < S3Store.maxParts else { throw .failed("a file of this size can't be sent in parts") }
        let index = etags.count
        etags.append(nil)
        active += 1
        return index
    }

    func done(_ index: Int, _ outcome: Result<String, StoreError>) {
        condition.lock()
        defer { condition.unlock() }
        switch outcome {
        case .success(let etag): etags[index] = etag
        case .failure(let error): if failure == nil { failure = error }
        }
        active -= 1
        condition.broadcast()
    }

    func waitUntilIdle() {
        condition.lock()
        defer { condition.unlock() }
        while active > 0 { condition.wait() }
    }

    func result() throws(StoreError) -> [String] {
        waitUntilIdle()
        condition.lock()
        defer { condition.unlock() }
        if let failure { throw .failed(S3Store.message(failure)) }
        let all = etags.compactMap { $0 }
        guard all.count == etags.count else { throw .failed("a part of the upload wasn't sent") }
        return all
    }
}

/// What the multipart path did, for tests.
final class MultipartStats: @unchecked Sendable {
    private let lock = NSLock()
    private var largest = 0
    private var parts = 0
    private var last: (parts: TimeInterval, completion: TimeInterval, check: TimeInterval, completionNamedVersion: Bool)?
    var largestBuffer: Int { lock.withLock { largest } }
    var partsSent: Int { lock.withLock { parts } }
    /// What the last finished upload took: sending its parts, the provider's completion (its answer awaited), and the
    /// check of the completed object; and whether the completion's answer named the object's version.
    var lastUpload: (parts: TimeInterval, completion: TimeInterval, check: TimeInterval, completionNamedVersion: Bool)? {
        lock.withLock { last }
    }
    func held(_ n: Int) { lock.withLock { largest = max(largest, n) } }
    func partSent() { lock.withLock { parts += 1 } }
    func finished(parts: TimeInterval, completion: TimeInterval, check: TimeInterval, completionNamedVersion: Bool) {
        lock.withLock { last = (parts, completion, check, completionNamedVersion) }
    }
}

/// This installation's open multipart uploads for one vault: a file per upload in the vault's scratch folder
/// (`multipart/`), written before any part is sent and removed once the provider has no
/// such upload. Only what is recorded here is ever aborted by ``S3Store/cleanUpAbandonedUploads()``.
struct MultipartJournal {
    struct Record: Codable, Equatable {
        var key: String
        var uploadID: String
        /// Unix seconds, by this Mac's clock.
        var started: Double
    }

    let directory: URL

    init(directory scratch: URL) { directory = scratch.appending(path: "multipart", directoryHint: .isDirectory) }

    private func url(_ uploadID: String) -> URL {
        let name = SHA256.hash(data: Data(uploadID.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(name).json")
    }

    /// Durable before it returns true.
    func add(_ r: Record) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(r)
            let target = url(r.uploadID)
            let tmp = directory.appending(path: ".\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(atPath: tmp.path(percentEncoded: false), contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else { return false }
            let h = try FileHandle(forWritingTo: tmp)
            try h.write(contentsOf: data)
            try h.synchronize()
            try h.close()
            guard rename(tmp.path(percentEncoded: false), target.path(percentEncoded: false)) == 0 else {
                try? FileManager.default.removeItem(at: tmp)
                return false
            }
            return true
        } catch {
            return false
        }
    }

    func remove(_ r: Record) { remove(uploadID: r.uploadID) }
    func remove(uploadID: String) { try? FileManager.default.removeItem(at: url(uploadID)) }

    func records() -> [Record] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { u in
            (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
        }
    }
}
