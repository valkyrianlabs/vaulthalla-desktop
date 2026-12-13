public import Foundation
import Darwin
import CryptoKit
import VHRecovery

/// A private directory containing one Desktop-held vault. The engine owns the keys and the
/// manifest chain. This adapter only persists sealed bytes and serializes conditional commits.
/// Retains every committed generation. Physical reclamation requires a separate retention decision.
public final class LocalOpaqueStore: VaultStore, @unchecked Sendable {
    public let versionLog = false
    public let immutableContent = true
    private let objects: Int32
    private let manifests: Int32
    private static let root = ".vaulthalla/root"
    private static let limit = 256 << 20

    public init(directory: URL) throws(StoreError) {
        guard directory.isFileURL else { throw .failed("Expected a local vault directory") }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw .failed("Cannot create the local vault directory") }
        let base = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { throw .failed("Cannot open the local vault directory") }
        defer { Darwin.close(base) }
        func folder(_ name: String) throws(StoreError) -> Int32 {
            guard mkdirat(base, name, 0o700) == 0 || errno == EEXIST else { throw .failed("Cannot create vault storage") }
            let fd = openat(base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw .failed("Cannot open vault storage") }
            return fd
        }
        let files = try folder("objects")
        do { manifests = try folder("manifests") } catch { Darwin.close(files); throw error }
        objects = files
    }

    deinit { Darwin.close(objects); Darwin.close(manifests) }

    private static func names(_ directory: Int32) throws(StoreError) -> [String] {
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw .failed("Cannot read vault directory") }
        guard let stream = fdopendir(fd) else { Darwin.close(fd); throw .failed("Cannot list vault directory") }
        defer { closedir(stream) }
        var names = [String]()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw .failed("Incomplete vault listing") }
                return names
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != "..", !name.hasPrefix(".stage-") { names.append(name) }
        }
    }

    private func latest() throws(StoreError) -> UInt64? {
        var result: UInt64?
        for name in try Self.names(manifests) {
            guard let n = UInt64(name), n > 0, String(n) == name else { throw .failed("Invalid manifest generation") }
            result = max(result ?? 0, n)
        }
        return result
    }

    private static func id(_ key: String) throws(StoreError) -> String {
        guard key.hasPrefix("objects/"), let uid = Uid(base32: String(key.dropFirst(8))) else {
            throw .failed("Expected an immutable object id")
        }
        return uid.base32
    }

    private func file(_ key: String, versionID: String?) throws(StoreError) -> (Int32, UInt64) {
        guard versionID == nil else { throw .conditionsUnsupported }
        let directory: Int32
        let name: String
        if key == Self.root {
            guard let generation = try latest() else { throw .notFound }
            directory = manifests
            name = String(generation)
        } else {
            directory = objects
            name = try Self.id(key)
        }
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT, directory == objects { throw .notFound }
        guard fd >= 0 else { throw .failed("Cannot open sealed object") }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else {
            Darwin.close(fd)
            throw .failed("Invalid sealed object")
        }
        return (fd, UInt64(st.st_size))
    }

    private static func read(_ fd: Int32, offset: UInt64, size: UInt64) throws(StoreError) -> Data {
        guard size <= limit, offset <= Int64.max else { throw .failed("Invalid sealed range") }
        var data = Data(count: Int(size))
        let ok = data.withUnsafeMutableBytes { bytes -> Bool in
            var done = 0
            while done < bytes.count {
                let n = pread(fd, bytes.baseAddress!.advanced(by: done), bytes.count - done, Int64(offset) + Int64(done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
        guard ok else { throw .failed("Incomplete sealed object") }
        return data
    }

    private static func identity(_ bytes: Data) -> StoredObject {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return StoredObject(etag: "\"\(digest)\"", versionID: nil)
    }

    public func get(_ key: String, versionID: String?) throws(StoreError) -> ObjectBody {
        let (fd, total) = try file(key, versionID: versionID)
        defer { Darwin.close(fd) }
        let bytes = try Self.read(fd, offset: 0, size: total)
        return ObjectBody(bytes: bytes, object: Self.identity(bytes))
    }

    public func getRange(_ key: String, versionID: String?, offset: UInt64, length: UInt64) throws(StoreError)
        -> (bytes: Data, total: UInt64)
    {
        let (fd, total) = try file(key, versionID: versionID)
        defer { Darwin.close(fd) }
        if offset >= total { return (Data(), total) }
        return (try Self.read(fd, offset: offset, size: min(length, total - offset)), total)
    }

    public func head(_ key: String) throws(StoreError) -> StoredObject { try get(key, versionID: nil).object }

    public func put(_ key: String, _ bytes: UnsafeRawBufferPointer, condition: PutCondition) throws(StoreError) -> StoredObject {
        let data = Data(bytes)
        if !key.hasPrefix("manifests/") {
            guard condition == .ifAbsent else { throw .conditionsUnsupported }
            let upload = try beginContent(key, size: UInt64(bytes.count))
            try upload.write(bytes)
            _ = try upload.finish()
            return Self.identity(data)
        }
        let name = String(key.dropFirst("manifests/".count))
        guard let n = UInt64(name), n > 0, String(n) == name, !data.isEmpty, data.count <= Self.limit else {
            throw .failed("Invalid manifest")
        }
        // A fresh descriptor for each operation makes the lock effective across threads and processes.
        let fd = openat(manifests, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw .failed("Cannot open manifest directory") }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw .failed("Cannot lock manifest directory") }
        let current = try latest()
        switch condition {
        case .ifAbsent where current == nil: break
        case .ifMatch(let expected):
            guard let current, n > current, n - current == 1, try head(Self.root).etag == expected else {
                throw .preconditionFailed
            }
        default: throw .preconditionFailed
        }
        let stage = try Upload(store: self, directory: manifests, name: name, size: UInt64(data.count))
        try stage.write(bytes)
        _ = try stage.finish()
        return Self.identity(data)
    }

    public func list(prefix: String) throws(StoreError) -> [ListedObject] {
        guard prefix == "objects/" else { throw .conditionsUnsupported }
        var result = [ListedObject]()
        for name in try Self.names(objects) {
            let key = prefix + name
            let (fd, size) = try file(key, versionID: nil)
            Darwin.close(fd)
            result.append(ListedObject(key: key, size: size, lastModified: 0, etag: ""))
        }
        return result.sorted { $0.key < $1.key }
    }

    public func versions(_ key: String, stopAt: String?, underPrefix: Bool) throws(StoreError) -> [ListedVersion] {
        // No provider version ids. Historical roots have their own generation keys.
        []
    }

    public func remove(_ key: String, versionID: String?) throws(StoreError) {
        // Leave the owner's removal pending while older roots may reference the generation.
        throw .conditionsUnsupported
    }

    public func beginContent(_ key: String, size: UInt64?) throws(StoreError) -> any ContentUpload {
        try Upload(store: self, directory: objects, name: Self.id(key), size: size)
    }

    private final class Upload: ContentUpload, @unchecked Sendable {
        private let store: LocalOpaqueStore
        private let directory: Int32
        private let name: String
        private let expected: UInt64?
        private let temporary = ".stage-" + UUID().uuidString
        private let lock = NSLock()
        private var fd: Int32
        private var count: UInt64 = 0

        init(store: LocalOpaqueStore, directory: Int32, name: String, size: UInt64?) throws(StoreError) {
            self.store = store
            self.directory = directory
            self.name = name
            expected = size
            fd = openat(directory, temporary, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw .failed("Cannot stage sealed object") }
        }

        deinit { abort() }
        private func discard() {
            if fd >= 0 {
                unlinkat(directory, temporary, 0)
                Darwin.close(fd)
                fd = -1
            }
        }

        func abort() { lock.withLock { discard() } }

        func write(_ bytes: UnsafeRawBufferPointer) throws(StoreError) {
            lock.lock()
            defer { lock.unlock() }
            guard fd >= 0 else { throw .failed("Closed upload") }
            var done = 0
            while done < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: done), bytes.count - done)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { discard(); throw .failed("Cannot write sealed object") }
                done += n
                count += UInt64(n)
            }
        }

        func finish() throws(StoreError) -> StoredObject {
            lock.lock()
            defer { discard(); lock.unlock() }
            guard fd >= 0, expected == nil || expected == count, fcntl(fd, F_FULLFSYNC) == 0 else {
                throw .failed("Cannot flush sealed object")
            }
            if linkat(directory, temporary, directory, name, 0) != 0 {
                guard errno == EEXIST else { throw .failed("Cannot install sealed object") }
                guard directory == store.objects else { throw .preconditionFailed }
                let (prior, total) = try store.file("objects/" + name, versionID: nil)
                defer { Darwin.close(prior) }
                guard total == count else { throw .preconditionFailed }
                var at: UInt64 = 0
                while at < count {
                    let n = min(1 << 20, count - at)
                    guard try LocalOpaqueStore.read(prior, offset: at, size: n)
                        == LocalOpaqueStore.read(fd, offset: at, size: n) else { throw .preconditionFailed }
                    at += n
                }
            }
            guard fsync(directory) == 0 else { throw .outcomeUnknown("Cannot flush vault directory") }
            return StoredObject(etag: nil, versionID: nil)
        }
    }
}
