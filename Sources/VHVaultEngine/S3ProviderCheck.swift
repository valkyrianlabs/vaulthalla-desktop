public import Foundation
import VHRecovery

/// Whether the person's own bucket can keep a Desktop-held vault as immutable objects (design/desktop-vaults.md,
/// "Storage and migration": a direct S3 store uses immutable objects only once the provider is verified for create-only
/// PUTs and multipart completions, native versions and conditional root writes; the engine never probes, the vault's
/// record says). The same requests vaulthalla-server's bucket probe makes (`design/encryption/06-publish-without-
/// preconditions.md` §7: `If-None-Match: *` taken then refused, `If-Match` refused when wrong and taken when right,
/// distinct versions newest first, a GET by version id), plus the one the immutable store adds: a multipart completion
/// with `If-None-Match: *` refused on a key that exists. All of them on `.vaulthalla/probe/<random uid>` (opaque_v1's
/// allowlist), whose versions are deleted by id afterwards. The bucket must be empty: one vault per bucket.
///
/// Nothing here is cryptographic, and nothing reads or writes a key: the store signs with the key the person gave and
/// never logs it.
public enum S3ProviderCheck {
    /// Why the bucket can't keep a vault (nothing of a vault was written to it).
    public enum Refusal: Error, Sendable, Equatable {
        /// The provider refused the key (401 or 403): wrong key ID or application key, or a key without access to this
        /// bucket.
        case keyRefused
        /// The bucket already holds objects.
        case notEmpty
        /// The provider refuses conditional writes (501, or 400 `NotImplemented`).
        case conditionsUnsupported
        /// The provider took a conditional write it should have refused (it ignores the condition).
        case conditionsIgnored
        /// The bucket doesn't keep versions of an object (versioning off, or versions without ids).
        case noVersions
        /// A multipart upload's completion overwrote an object it should have refused to replace.
        case completionNotConditional
        /// The provider answered something else, or couldn't be reached.
        case unreachable(String)

        public var sentence: String {
            switch self {
            case .keyRefused:
                "The storage provider refused this key. Check the key ID and the application key, and that the key may read and write this bucket."
            case .notEmpty: "This bucket already holds files. A vault needs a bucket of its own: make an empty one and use it."
            case .conditionsUnsupported:
                "This storage provider doesn't support conditional writes, which a vault needs so that nothing in it is ever overwritten."
            case .conditionsIgnored:
                "This storage provider ignored a conditional write, so it could overwrite what a vault stores. Use another provider or bucket."
            case .noVersions: "This bucket doesn't keep versions. Turn on versioning (object versions) for it, then check again."
            case .completionNotConditional:
                "This storage provider let a large upload replace a file it should have kept, so it could overwrite what a vault stores."
            case .unreachable(let why): "The bucket couldn't be checked: \(why)."
            }
        }
    }

    static let prefix = ".vaulthalla/probe/"

    /// Checks the bucket `credentials` name. Blocking (network): call it off Swift's cooperative pool. Throws the first
    /// refusal; returns when the bucket can keep a vault as immutable objects.
    public static func check(credentials: any S3CredentialSource, scratch: URL) throws(Refusal) {
        try check(S3Store(credentials: credentials, scratch: scratch))
    }

    public static func check(_ s: S3Store) throws(Refusal) { try check(s, pageSize: 1000) }

    /// `pageSize`: how many entries a listing asks for per page (tests make it small).
    static func check(_ s: S3Store, pageSize: Int) throws(Refusal) {
        // Empty means empty: every current object, and every older version and delete marker, page after page. Only an
        // earlier check's leftovers under the probe prefix (an interrupted check) may be there; they are deleted. Proven
        // not empty at the first other key, without reading further.
        try requireOnlyProbes(listing: { token in
            var query = [("list-type", "2"), ("max-keys", String(pageSize))]
            if let token { query.append(("continuation-token", token)) }
            return S3Store.Call(method: "GET", query: query)
        }, records: ["Contents"], next: { page in page.top["NextContinuationToken"] }, s)
        var leftovers: [(key: String, version: String)] = []
        try requireOnlyProbes(listing: { marker in
            var query = [("versions", ""), ("max-keys", String(pageSize))]
            if let marker {
                let parts = marker.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                query.append(("key-marker", String(parts[0])))
                if parts.count > 1, !parts[1].isEmpty { query.append(("version-id-marker", String(parts[1]))) }
            }
            return S3Store.Call(method: "GET", query: query)
        }, records: ["Version", "DeleteMarker"], next: { page in
            page.top["NextKeyMarker"].map { $0 + "\n" + (page.top["NextVersionIdMarker"] ?? "") }
        }, s) { record in
            if let key = record.fields["Key"] { leftovers.append((key, record.fields["VersionId"] ?? "null")) }
        }
        for leftover in leftovers {
            let (b, r) = try send(s, S3Store.Call(method: "DELETE", key: leftover.key, query: [("versionId", leftover.version)], write: true))
            guard (200 ..< 300).contains(r.statusCode) || r.statusCode == 404 else { throw unexpected(r, b) }
        }

        let key = prefix + Uid.random().base32
        defer { cleanUp(s, key) }
        let first = Data("vaulthalla bucket check 1".utf8), second = Data("vaulthalla bucket check 2".utf8)

        // Create-only: taken once, then refused.
        let (b1, r1) = try put(s, key, first, [("if-none-match", "*")])
        if conditionRefused(r1, b1) { throw .conditionsUnsupported }
        try ok(r1, b1)
        let (b2, r2) = try put(s, key, second, [("if-none-match", "*")])
        if (200 ..< 300).contains(r2.statusCode) { throw .conditionsIgnored }
        if conditionRefused(r2, b2) { throw .conditionsUnsupported }
        guard r2.statusCode == 412 else { throw unexpected(r2, b2) }

        // A conditional root write: refused with the wrong ETag, taken with the right one.
        let (b3, r3) = try put(s, key, second, [("if-match", "\"0000000000000000000000000000000f\"")])
        if (200 ..< 300).contains(r3.statusCode) { throw .conditionsIgnored }
        if conditionRefused(r3, b3) { throw .conditionsUnsupported }
        guard r3.statusCode == 412 else { throw unexpected(r3, b3) }
        guard let etag1 = r1.value(forHTTPHeaderField: "ETag") else { throw .unreachable("the provider named no ETag") }
        let (b4, r4) = try put(s, key, second, [("if-match", etag1)])
        if conditionRefused(r4, b4) { throw .conditionsUnsupported }
        try ok(r4, b4)

        // Native versions: two of them, distinct ids, newest first, the older one readable by its id.
        let v1 = r1.value(forHTTPHeaderField: "x-amz-version-id"), v2 = r4.value(forHTTPHeaderField: "x-amz-version-id")
        guard let v1, let v2, !v1.isEmpty, !v2.isEmpty, v1 != "null", v2 != "null", v1 != v2 else { throw .noVersions }
        let (vb, vr) = try send(s, S3Store.Call(method: "GET", query: [("versions", ""), ("prefix", key)]))
        try ok(vr, vb)
        let listedVersions = XMLRecords.parse(vb, records: ["Version"]).records
            .filter { $0.fields["Key"] == key }.compactMap { $0.fields["VersionId"] }
        guard listedVersions.count >= 2, Array(listedVersions.prefix(2)) == [v2, v1] else { throw .noVersions }
        let (old, or) = try send(s, S3Store.Call(method: "GET", key: key, query: [("versionId", v1)]))
        try ok(or, old)
        guard old == first else { throw .noVersions }

        // A multipart completion may not replace the object either.
        let (cb, cr) = try send(s, S3Store.Call(method: "POST", key: key, query: [("uploads", "")]))
        try ok(cr, cb)
        guard let upload = XMLRecords.parse(cb, records: []).top["UploadId"], !upload.isEmpty else {
            throw .unreachable("the provider started no upload")
        }
        defer { _ = try? send(s, S3Store.Call(method: "DELETE", key: key, query: [("uploadId", upload)], write: true)) }
        let part = Data("vaulthalla bucket check part".utf8)
        let (pb, pr) = try send(s, S3Store.Call(method: "PUT", key: key, query: [("partNumber", "1"), ("uploadId", upload)],
                                                payloadHash: SigV4.sha256Hex(part), write: true), body: .data(part))
        try ok(pr, pb)
        guard let partTag = pr.value(forHTTPHeaderField: "ETag") else { throw .unreachable("the provider named no part") }
        let xml = Data(("<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Part><PartNumber>1</PartNumber><ETag>"
            + S3Store.escaped(partTag) + "</ETag></Part></CompleteMultipartUpload>").utf8)
        let (db, dr) = try send(s, S3Store.Call(method: "POST", key: key, query: [("uploadId", upload)],
                                                headers: [("content-type", "application/xml"), ("if-none-match", "*")],
                                                payloadHash: SigV4.sha256Hex(xml), write: true), body: .data(xml))
        if (200 ..< 300).contains(dr.statusCode), XMLRecords.parse(db, records: []).top["Code"] == nil {
            throw .completionNotConditional
        }
        if conditionRefused(dr, db) { throw .conditionsUnsupported }
        guard dr.statusCode == 412 || XMLRecords.parse(db, records: []).top["Code"] == "PreconditionFailed" else {
            throw unexpected(dr, db)
        }
    }

    /// Lists every page of one listing (`listing` asks for the page after `marker`; `next` reads the next marker of a
    /// truncated page) and refuses at the first key outside the probe prefix. `each` sees every entry under it.
    private static func requireOnlyProbes(listing: (String?) -> S3Store.Call, records: Set<String>,
                                          next: (XMLRecords) -> String?, _ s: S3Store,
                                          each: (XMLRecords.Record) -> Void = { _ in }) throws(Refusal)
    {
        var marker: String?
        var pages = 0
        repeat {
            let (data, r) = try send(s, listing(marker))
            // A listing of versions the provider refuses: the bucket can't show what it keeps, nor pass the check of
            // versions below.
            if conditionRefused(r, data) || r.statusCode == 405 { throw .noVersions }
            try ok(r, data)
            let page = XMLRecords.parse(data, records: records)
            for record in page.records {
                guard let key = record.fields["Key"], key.hasPrefix(prefix) else { throw .notEmpty }
                each(record)
            }
            guard page.top["IsTruncated"] == "true" else { return }
            guard let following = next(page), following != marker else {
                throw .unreachable("the provider's listing of the bucket didn't go on past a page")
            }
            marker = following
            pages += 1
        } while pages < 10_000
        throw .unreachable("the bucket holds too many leftovers of earlier checks")
    }

    private static func put(_ s: S3Store, _ key: String, _ body: Data, _ headers: [(String, String)]) throws(Refusal)
        -> (Data, HTTPURLResponse)
    {
        try send(s, S3Store.Call(method: "PUT", key: key, headers: headers, payloadHash: SigV4.sha256Hex(body), write: true),
                 body: .data(body))
    }

    private static func send(_ s: S3Store, _ call: S3Store.Call, body: S3Store.Body = .none) throws(Refusal)
        -> (Data, HTTPURLResponse)
    {
        do {
            let (data, r) = try s.send(call, body: body)
            if r.statusCode == 401 || r.statusCode == 403 { throw Refusal.keyRefused }
            return (data, r)
        } catch let refusal as Refusal {
            throw refusal
        } catch {
            switch error as? StoreError {
            case .failed(let why)?, .outcomeUnknown(let why)?: throw .unreachable(why)
            default: throw .unreachable("the request failed")
            }
        }
    }

    private static func ok(_ r: HTTPURLResponse, _ data: Data) throws(Refusal) {
        guard (200 ..< 300).contains(r.statusCode) else { throw unexpected(r, data) }
    }

    /// 501, or 400 `NotImplemented`: the provider refuses the condition itself.
    private static func conditionRefused(_ r: HTTPURLResponse, _ data: Data) -> Bool {
        r.statusCode == 501 || (r.statusCode == 400 && XMLRecords.parse(data, records: []).top["Code"] == "NotImplemented")
    }

    private static func unexpected(_ r: HTTPURLResponse, _ data: Data) -> Refusal {
        r.statusCode == 404 ? .unreachable("the bucket wasn't found") : .unreachable(S3Store.failure(data, r))
    }

    /// Deletes every version of the probe key by id (best effort: a protected bucket keeps them).
    private static func cleanUp(_ s: S3Store, _ key: String) {
        guard let (vb, vr) = try? send(s, S3Store.Call(method: "GET", query: [("versions", ""), ("prefix", key)])),
              (200 ..< 300).contains(vr.statusCode) else { return }
        for v in XMLRecords.parse(vb, records: ["Version", "DeleteMarker"]).records where v.fields["Key"] == key {
            guard let id = v.fields["VersionId"] else { continue }
            _ = try? send(s, S3Store.Call(method: "DELETE", key: key, query: [("versionId", id)], write: true))
        }
    }
}
