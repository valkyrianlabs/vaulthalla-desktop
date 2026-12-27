public import Foundation
import os

/// Which local file an upload is sending: its path plus size, modification time, inode and device. A file whose
/// identity changed since a part was sent is a different file, so its parts can't be resumed.
public struct SourceIdentity: Codable, Hashable, Sendable {
    public var size: Int64
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: Int64
    public var inode: UInt64
    public var device: Int64

    public init(size: Int64, modifiedSeconds: Int64, modifiedNanoseconds: Int64, inode: UInt64, device: Int64) {
        self.size = size
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
        self.inode = inode
        self.device = device
    }

    /// The file's own date as a server takes it, in seconds; nil, "not known", for what no file can have (before 1970, or years
    /// after 9999 from a damaged file system). A date is never a reason to refuse a file.
    public var ownDate: Int64? { (1...253_402_300_799).contains(modifiedSeconds) ? modifiedSeconds : nil }

    /// The identity of the file at `url` now (following a symlink), or nil when it can't be read.
    public static func of(_ url: URL) -> SourceIdentity? {
        try? read(url).get()
    }

    /// The identity of the file at `url` now, or why `stat(2)` failed.
    static func read(_ url: URL) -> Result<SourceIdentity, POSIXError> {
        var info = stat()
        guard stat(url.path(percentEncoded: false), &info) == 0 else {
            return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
        return .success(SourceIdentity(size: Int64(info.st_size), modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                                       modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                                       inode: UInt64(info.st_ino), device: Int64(info.st_dev)))
    }

    func matches(_ current: SourceIdentity?, sameVolume: Bool) -> Bool {
        guard let current else { return false }
        return size == current.size && modifiedSeconds == current.modifiedSeconds &&
            modifiedNanoseconds == current.modifiedNanoseconds && inode == current.inode &&
            (sameVolume || device == current.device)
    }
}

/// The original volume and a path within it. A reconnect may change both the mount point and st_dev.
public struct UploadSourceVolume: Codable, Hashable, Sendable {
    let uuid: String
    let relativePath: String
    /// The volume's name when the upload was planned ("Photos"), for "Waiting for Photos"; nil in older records.
    var name: String? = nil

    /// The drive's name for the Transfers panel.
    public var displayName: String { name.map { "“\($0)”" } ?? "the external drive" }

    static func of(_ source: URL) -> Self? {
        let url = source.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey, .volumeLocalizedNameKey,
                                                             .volumeIsInternalKey, .volumeIsLocalKey]),
              values.volumeIsLocal == true, values.volumeIsInternal == false,
              let uuid = values.volumeUUIDString, let root = values.volume?.standardizedFileURL
        else { return nil }
        let rootPath = root.path(percentEncoded: false)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let path = url.path(percentEncoded: false)
        guard path.hasPrefix(prefix) else { return nil }
        return Self(uuid: uuid, relativePath: String(path.dropFirst(prefix.count)), name: values.volumeLocalizedName)
    }

    func contains(_ source: URL) -> Bool {
        let fresh = URL(filePath: source.path(percentEncoded: false)).resolvingSymlinksInPath()
        return (try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == uuid
    }

    /// `source` while it is still on the volume, else the same relative path under the volume's current mount point;
    /// nil while no volume with its UUID is mounted.
    func locate(from source: URL?) -> URL? {
        if let source, contains(source) { return source }
        return Self.path(relativePath, on: mountedRoot())
    }

    public var isMounted: Bool { mountedRoot() != nil }

    /// Whether the file can be reached again: its volume is mounted and the file can be stat'ed (or is gone from a
    /// volume that is plainly there). False while the drive is unplugged or still going away. An upload waiting for
    /// its drive waits until this holds.
    public func isReachable(probe: any SourceVolumeProbe = SystemVolumeProbe()) -> Bool {
        reachable(from: nil, probe: probe) != nil
    }

    /// Where the file is now, or nil while its drive is gone or going: the volume isn't mounted, its device no longer
    /// answers, or the file can't be stat'ed for any reason but its absence (a mount being torn down lists its root
    /// for a moment after its files stop answering).
    func reachable(from source: URL?, probe: any SourceVolumeProbe) -> URL? {
        guard let located = probe.locate(self, from: source), probe.isPresent(self) else { return nil }
        if case .failure(let error) = probe.identity(of: located), error.code != .ENOENT, error.code != .ENOTDIR {
            return nil
        }
        return located
    }

    func mountedRoot() -> URL? {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey],
                                                            options: []) ?? []
        return volumes.first(where: contains)
    }

    static func path(_ relative: String, on root: URL?) -> URL? {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard let root, !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return root.appending(path: relative)
    }
}

/// What an upload asks the file system about a source on an external drive. The seam lets tests stand in for a
/// drive being unplugged; ``SystemVolumeProbe`` is the real one.
public protocol SourceVolumeProbe: Sendable {
    /// `source` while it is still on the volume, else the same relative path under the volume's current mount point;
    /// nil while no volume with its UUID is mounted.
    func locate(_ volume: UploadSourceVolume, from source: URL?) -> URL?
    /// `stat(2)` of `url`: the file's identity, or why it can't be read.
    func identity(of url: URL) -> Result<SourceIdentity, POSIXError>
    /// Whether the volume is mounted and its device still answers (a drive being unplugged loses its device node
    /// before macOS finishes unmounting it).
    func isPresent(_ volume: UploadSourceVolume) -> Bool
}

public struct SystemVolumeProbe: SourceVolumeProbe {
    public init() {}

    public func locate(_ volume: UploadSourceVolume, from source: URL?) -> URL? {
        volume.locate(from: source)
    }

    public func identity(of url: URL) -> Result<SourceIdentity, POSIXError> {
        SourceIdentity.read(url)
    }

    public func isPresent(_ volume: UploadSourceVolume) -> Bool {
        guard let root = volume.mountedRoot() else { return false }
        var info = statfs()
        guard statfs(root.path(percentEncoded: false), &info) == 0 else { return false }
        let device = withUnsafeBytes(of: info.f_mntfromname) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        // A disk's volume: its device node goes away with the drive.
        guard device.hasPrefix("/dev/") else { return true }
        var node = stat()
        return stat(device, &node) == 0
    }
}

/// What a write may only do on the server (one per file of a resumable session).
public enum UploadPrecondition: Codable, Hashable, Sendable {
    /// The target must not exist (`duplicate_policy: "reject"`, the upload session's rule).
    case reject
    /// Create only (`if_none_match: "*"`): 412 when anything is there.
    case createOnly
    /// Replace while the file is still this `content_version` (`if_match`, compare-and-swap at commit).
    case replace(String)
}

/// One resumable upload as it is persisted between runs (and app launches): the files, where each goes, the session
/// each is in, and the ranges the node acknowledged as durably stored. Paths are the user's own data: the record is
/// kept 0600 in the app's Application Support and never logged in the clear.
public struct ResumableUploadRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var vaultID: Int64
    /// The vault folder the files go into.
    public var directory: String
    public var createdAt: Date
    public var files: [File]

    public struct File: Codable, Sendable, Hashable {
        public var source: URL
        /// Relative to ``ResumableUploadRecord/directory`` ("photos/2024/a.jpg").
        public var relativePath: String
        /// The vault path it goes to.
        public var path: String
        public var size: Int64
        public var mimeType: String?
        public var sourceVolume: UploadSourceVolume?
        public var precondition: UploadPrecondition
        /// A person was asked before this replaces what is there; nil in older records.
        public var confirmed: Bool?
        /// The source is the person's own file, so its modification date is the content's. Not so for a copy made to send.
        public var hasOwnDate: Bool?
        /// The source as it was when its first byte was sent; nil before.
        public var identity: SourceIdentity?
        public var state: State
        /// Why it failed, in words.
        public var failure: String?
        /// The session it is in, and its id there.
        public var uploadID: String?
        public var fileID: String?
        /// What the node acknowledged as durably stored.
        public var stored: ByteRanges
        /// How often it started over (the source changed, the key rotated, the session expired).
        public var restarts: Int

        public enum State: String, Codable, Sendable, Hashable {
            case pending, committed, failed
        }

        public init(source: URL, relativePath: String, path: String, size: Int64, mimeType: String?,
                    precondition: UploadPrecondition, confirmed: Bool? = nil) {
            self.source = source
            self.relativePath = relativePath
            self.path = path
            self.size = size
            self.mimeType = mimeType
            self.precondition = precondition
            self.confirmed = confirmed
            state = .pending
            stored = ByteRanges()
            restarts = 0
        }
    }

    public init(id: UUID = UUID(), vaultID: Int64, directory: String, files: [File], createdAt: Date = Date()) {
        self.id = id
        self.vaultID = vaultID
        self.directory = directory
        self.files = files
        self.createdAt = createdAt
    }

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// Bytes the node holds: committed files whole, pending ones as acknowledged.
    public var storedBytes: Int64 {
        files.reduce(0) { total, file in
            total + (file.state == .committed ? file.size : min(file.size, file.stored.byteCount))
        }
    }

    /// The vault folders the files go into.
    public var folders: Set<String> {
        Set(files.map { VaultPathString.parent(of: $0.path) }).union([VaultPathString.normalize(directory)])
    }
}

/// Persisted resumable uploads: one JSON file per upload in `directory` (Application Support, per node), written
/// atomically with mode 0600 after each change of substance (throttled by the uploader), removed when the upload ends.
public final class ResumableStore: Sendable {
    public let directory: URL
    private let log = Logger(subsystem: "sh.vaulthalla.app", category: "resumable-store")

    public init(directory: URL) {
        self.directory = directory
    }

    private func file(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString.lowercased()).json", directoryHint: .notDirectory)
    }

    public func save(_ record: ResumableUploadRecord) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let target = file(record.id)
            let temp = directory.appending(path: ".\(UUID().uuidString).tmp")
            guard manager.createFile(atPath: temp.path(percentEncoded: false), contents: nil,
                                     attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
            defer { try? manager.removeItem(at: temp) }
            let handle = try FileHandle(forWritingTo: temp)
            defer { try? handle.close() }
            // Keep the existing JSON shape and publish it atomically. Encoding a large folder's entire manifest
            // at once can momentarily allocate several times the size of the file list.
            let header = Header(id: record.id, vaultID: record.vaultID, directory: record.directory, createdAt: record.createdAt)
            try handle.write(contentsOf: encoder.encode(header).dropLast())
            try handle.write(contentsOf: Data(",\"files\":[".utf8))
            for start in stride(from: 0, to: record.files.count, by: 256) {
                if start > 0 { try handle.write(contentsOf: Data(",".utf8)) }
                let end = min(start + 256, record.files.count)
                let page = try encoder.encode(Array(record.files[start ..< end]))
                try handle.write(contentsOf: page.dropFirst().dropLast())
            }
            try handle.write(contentsOf: Data("]}".utf8))
            try handle.close()
            if rename(temp.path(percentEncoded: false), target.path(percentEncoded: false)) != 0 {
                throw POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO)
            }
        } catch {
            log.error("couldn't save upload \(record.id, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
    }

    private struct Header: Encodable {
        let id: UUID
        let vaultID: Int64
        let directory: String
        let createdAt: Date
    }

    public func load(_ id: UUID) -> ResumableUploadRecord? {
        guard let data = try? Data(contentsOf: file(id)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(ResumableUploadRecord.self, from: data)
    }

    /// Every persisted upload, oldest first. A file that doesn't decode is left alone (a newer build's).
    public func all() -> [ResumableUploadRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.compactMap { name -> ResumableUploadRecord? in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))) else { return nil }
            return load(id)
        }.sorted { $0.createdAt < $1.createdAt }
    }

    public func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }
}
