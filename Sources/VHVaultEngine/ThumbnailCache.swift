import Darwin
public import Foundation
import OSLog
import VHPreview
import VHRecovery

/// The plaintext of one file's thumbnails as Desktop seals it: which file and content generation they were made from,
/// and a JPEG per size. Binary, read strictly (every length bounded, nothing left over):
///
/// ```
/// "VHTB" 0x01                      magic, version
/// file uid                         26 bytes (lower-case base32)
/// u8 n, n bytes                    the generation (hex)
/// u8 count                         images, each: u16 size (px, long side), u32 length, length bytes (JPEG)
/// ```
///
/// All integers big-endian. The binding to the file lives here, inside the sealed bytes, so it is authenticated with them.
struct ThumbnailBundle: Equatable, Sendable {
    static let magic = Data("VHTB".utf8) + [1]
    /// No bundle is larger (three JPEGs of at most 512 px are far smaller).
    static let maxBytes = 8 << 20

    var fileUID: String
    var generation: String
    var images: [Int: Data]

    func encoded() -> Data? {
        let uid = Data(fileUID.utf8)
        let generation = Data(generation.utf8)
        guard uid.count == Uid.textCount, generation.count <= 255, images.count <= 255 else { return nil }
        var out = Self.magic + uid
        out.append(UInt8(generation.count))
        out.append(generation)
        out.append(UInt8(images.count))
        for (size, jpeg) in images.sorted(by: { $0.key < $1.key }) {
            guard size > 0, size <= Int(UInt16.max), jpeg.count <= Int(UInt32.max) else { return nil }
            out.append(contentsOf: [UInt8(size >> 8), UInt8(size & 0xff)])
            let n = UInt32(jpeg.count)
            out.append(contentsOf: [UInt8(n >> 24), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)])
            out.append(jpeg)
        }
        return out.count <= Self.maxBytes ? out : nil
    }

    init(fileUID: String, generation: String, images: [Int: Data]) {
        self.fileUID = fileUID
        self.generation = generation
        self.images = images
    }

    init?(decoding data: Data) {
        guard data.count <= Self.maxBytes else { return nil }
        var reader = ByteReader(Data(data))
        guard reader.take(Self.magic.count) == Self.magic, let uid = reader.take(Uid.textCount),
              let generationLength = reader.byte(), let generation = reader.take(Int(generationLength)),
              let count = reader.byte() else { return nil }
        var images: [Int: Data] = [:]
        for _ in 0 ..< count {
            guard let size = reader.integer(2), let length = reader.integer(4), let jpeg = reader.take(length), size > 0,
                  images[size] == nil else { return nil }
            images[size] = jpeg
        }
        guard reader.atEnd, let fileUID = String(data: uid, encoding: .utf8), Uid(base32: fileUID) != nil,
              let generationText = String(data: generation, encoding: .utf8) else { return nil }
        self.init(fileUID: fileUID, generation: generationText, images: images)
    }

    private struct ByteReader {
        let data: Data
        var offset = 0
        init(_ data: Data) { self.data = data }
        var atEnd: Bool { offset == data.count }

        mutating func take(_ n: Int) -> Data? {
            guard n >= 0, n <= data.count - offset else { return nil }
            defer { offset += n }
            return data.subdata(in: offset ..< offset + n)
        }

        mutating func byte() -> UInt8? { take(1)?.first }

        mutating func integer(_ width: Int) -> Int? {
            take(width).map { $0.reduce(0) { $0 << 8 | Int($1) } }
        }
    }
}

/// This Mac's sealed thumbnails of one Desktop-held vault's files: one file per vault file, `<file uid>.vhthumb` in a
/// folder of its own beside the vault's state (the File Provider extension's App Group container, mode 0700), holding
/// the newest generation's thumbnails only.
///
/// ```
/// "VHTC" 0x01                      magic, version
/// object uid                       16 bytes: what the sealed object is bound to (DerivedSealer)
/// u8 n, n bytes                    the generation the thumbnails were made from (hex), to skip a stale file unopened
/// the rest                         the sealed ThumbnailBundle (VHF1 kind 1 under the vault's key)
/// ```
///
/// The clear prefix says what the vault's state file already says in the clear beside it (a file's uid and
/// generation); the generation is only a shortcut and is checked again inside the sealed bundle. A file that doesn't
/// open, or opens to another file or generation, is no thumbnail. Kept below ``capacity`` bytes: past it the files
/// written longest ago go first, down to three quarters of it.
final class ThumbnailCache: Sendable {
    static let magic = Data("VHTC".utf8) + [1]
    /// A cache file is never read past this size.
    static let maxFileBytes = ThumbnailBundle.maxBytes + (1 << 20)

    let directory: URL
    let capacity: Int
    private let log = Logger(subsystem: "sh.vaulthalla.app", category: "fileprovider-thumbnails")

    init(directory: URL, capacity: Int = 256 << 20) {
        self.directory = directory
        self.capacity = capacity
    }

    func url(_ fileUID: String) -> URL? {
        guard Uid(base32: fileUID) != nil else { return nil }
        return directory.appending(path: "\(fileUID).vhthumb", directoryHint: .notDirectory)
    }

    /// Seals `bundle` and keeps it, replacing the file's older thumbnails.
    func store(_ bundle: ThumbnailBundle, sealer: DerivedSealer) throws(VaultError) {
        guard let url = url(bundle.fileUID), let plaintext = bundle.encoded(),
              let generation = Optional(Data(bundle.generation.utf8)), generation.count <= 255 else {
            throw VaultError(local: "thumbnail_malformed", "thumbnail")
        }
        let objectUID = Uid.random()
        let sealed = try sealer.seal(plaintext, objectUID: objectUID)
        var file = Self.magic + objectUID.bytes
        file.append(UInt8(generation.count))
        file.append(generation)
        file.append(sealed)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Self.writePrivately(file, to: url)
        } catch {
            throw VaultError(local: "thumbnail_write", "The thumbnail couldn't be kept on this Mac.")
        }
        prune()
    }

    /// Whether the file's thumbnails of `generation` are kept (the clear prefix only; nothing opened).
    func has(fileUID: String, generation: String) -> Bool {
        guard let url = url(fileUID), let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: Self.magic.count + Uid.byteCount + 256),
              let prefix = Self.prefix(head) else { return false }
        return prefix.generation == generation
    }

    /// The file's thumbnails of `generation`, opened and checked; nil when there are none or they don't open.
    func load(fileUID: String, generation: String, sealer: DerivedSealer) -> ThumbnailBundle? {
        (try? sealer.withOpener { opener in load(fileUID: fileUID, generation: generation, opener: opener) }) ?? nil
    }

    /// ``load(fileUID:generation:sealer:)`` with a keyring already in hand (one per batch of Finder's).
    func load(fileUID: String, generation: String, opener: DerivedSealer.Opener) -> ThumbnailBundle? {
        guard let url = url(fileUID),
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= Self.maxFileBytes,
              let file = try? Data(contentsOf: url), let prefix = Self.prefix(file), prefix.generation == generation
        else { return nil }
        let bundle: ThumbnailBundle
        do {
            let plaintext = try opener.open(file.subdata(in: prefix.sealedOffset ..< file.count), objectUID: prefix.objectUID)
            guard let decoded = ThumbnailBundle(decoding: plaintext) else {
                log.error("a kept thumbnail is malformed")
                return nil
            }
            bundle = decoded
        } catch {
            log.error("a kept thumbnail doesn't open: \(error.name, privacy: .public)")
            return nil
        }
        guard bundle.fileUID == fileUID, bundle.generation == generation else {
            log.error("a kept thumbnail belongs to another file or version")
            return nil
        }
        return bundle
    }

    /// Deletes every kept thumbnail and the folder itself (the person turned them off for the vault).
    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The oldest files go while the folder holds more than ``capacity`` bytes, down to three quarters of it.
    func prune() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        else { return }
        var entries = files.filter { $0.pathExtension == "vhthumb" }.compactMap { url -> (URL, Int, Date)? in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > capacity else { return }
        entries.sort { $0.2 < $1.2 }
        for (url, size, _) in entries where total > capacity * 3 / 4 {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    private struct Prefix {
        var objectUID: Uid
        var generation: String
        var sealedOffset: Int
    }

    private static func prefix(_ data: Data) -> Prefix? {
        let bytes = [UInt8](data.prefix(magic.count + Uid.byteCount + 1 + 255))
        let uidStart = magic.count
        let lengthAt = uidStart + Uid.byteCount
        guard bytes.count > lengthAt, Data(bytes[0 ..< magic.count]) == magic,
              let objectUID = Uid(bytes: bytes[uidStart ..< lengthAt]) else { return nil }
        let n = Int(bytes[lengthAt])
        guard bytes.count >= lengthAt + 1 + n, let generation = String(bytes: bytes[(lengthAt + 1) ..< (lengthAt + 1 + n)], encoding: .utf8)
        else { return nil }
        return Prefix(objectUID: objectUID, generation: generation, sealedOffset: lengthAt + 1 + n)
    }

    /// `data` at `url` atomically (a temporary file, then a rename), mode 0600.
    private static func writePrivately(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).tmp", directoryHint: .notDirectory)
        guard FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}

/// Makes and keeps a Desktop-held vault's thumbnails in the background, from plaintext the File Provider extension
/// has in hand anyway (a file Finder hands over to upload, a file it downloaded): ``prepare(_:name:)`` copies the file
/// (an APFS clone, no bytes duplicated) while the system's URL is still valid, ``enqueue(_:fileUID:generation:sealer:)``
/// renders, seals and keeps it later, one file at a time and never on the operation's own path: Finder's upload or
/// download finishes first, and a thumbnail that can't be made is just absent. Nothing is copied, made or kept while
/// ``enabled`` says no (the person turned thumbnails off for the vault, or this Mac stopped holding it), and a
/// thumbnail finished just as they were turned off is deleted with the rest.
actor ThumbnailMaker {
    struct Prepared: Sendable {
        let url: URL
        let kind: ThumbnailRenderer.Kind
    }

    private struct Job {
        let prepared: Prepared
        let fileUID: String
        let generation: String
        let sealer: DerivedSealer
    }

    nonisolated let cache: ThumbnailCache
    nonisolated let renderer: ThumbnailRenderer
    nonisolated let scratch: URL
    /// Whether thumbnails are made and kept now; read at each step, since the choice changes in the app's process.
    nonisolated let enabled: @Sendable () -> Bool
    /// Jobs waiting at most; past it a new one is dropped (the file gets its thumbnail the next time it is downloaded).
    let maxQueued: Int
    private var queue: [Job] = []
    private var worker: Task<Void, Never>?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private let log = Logger(subsystem: "sh.vaulthalla.app", category: "fileprovider-thumbnails")

    /// `directory`: the vault's thumbnail folder (``ThumbnailCache``); copies wait in its `scratch` folder, emptied here
    /// (what a killed extension left). While thumbnails are off the whole folder goes (what an app that quit between
    /// recording the choice and deleting them left).
    init(directory: URL, renderer: ThumbnailRenderer = ThumbnailRenderer(), capacity: Int = 256 << 20, maxQueued: Int = 32,
         enabled: @escaping @Sendable () -> Bool = { true }) {
        cache = ThumbnailCache(directory: directory, capacity: capacity)
        self.renderer = renderer
        scratch = directory.appending(path: "scratch", directoryHint: .isDirectory)
        self.maxQueued = maxQueued
        self.enabled = enabled
        try? FileManager.default.removeItem(at: enabled() ? scratch : directory)
    }

    /// A private copy of the plaintext file at `source` for a later rendering, when a file named `name` gets thumbnails
    /// and is within the renderer's caps; nil otherwise. A clone only: a file that can't be cloned (another volume) is
    /// copied only when it is an image or PDF within the caps, never a video.
    nonisolated func prepare(_ source: URL, name: String) -> Prepared? {
        guard enabled(), let kind = ThumbnailRenderer.kind(forName: name),
              let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              renderer.accepts(kind, size: Int64(size)) else { return nil }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        // The extension keeps the name's extension: ImageIO and AVFoundation look at it.
        let ext = (name as NSString).pathExtension
        let copy = scratch.appending(path: "\(UUID().uuidString).\(ext)", directoryHint: .notDirectory)
        let cloned = source.withUnsafeFileSystemRepresentation { from in
            copy.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { return false }
                return clonefile(from, to, UInt32(CLONE_NOFOLLOW)) == 0
            }
        }
        if !cloned {
            guard kind != .video, (try? FileManager.default.copyItem(at: source, to: copy)) != nil else { return nil }
        }
        return Prepared(url: copy, kind: kind)
    }

    func enqueue(_ prepared: Prepared, fileUID: String, generation: String, sealer: DerivedSealer) {
        guard queue.count < maxQueued, enabled() else {
            discard(prepared)
            return
        }
        queue.append(Job(prepared: prepared, fileUID: fileUID, generation: generation, sealer: sealer))
        if worker == nil {
            worker = Task.detached(priority: .utility) { [weak self] in await self?.drain() }
        }
    }

    /// Returns once nothing is queued or being made (for tests).
    func idle() async {
        guard worker != nil || !queue.isEmpty else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func drain() async {
        while !queue.isEmpty {
            let job = queue.removeFirst()
            await make(job)
        }
        worker = nil
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func make(_ job: Job) async {
        defer { discard(job.prepared) }
        // This generation's thumbnails are kept already (made at the upload, now downloaded again).
        guard enabled(), !cache.has(fileUID: job.fileUID, generation: job.generation) else { return }
        guard let images = await renderer.render(job.prepared.url, kind: job.prepared.kind), enabled() else { return }
        do {
            try cache.store(ThumbnailBundle(fileUID: job.fileUID, generation: job.generation, images: images), sealer: job.sealer)
        } catch {
            log.error("a thumbnail wasn't kept: \(error.name, privacy: .public)")
        }
        // Turned off while it was being kept: the app recorded the choice before deleting, so this one goes too.
        if !enabled() { cache.removeAll() }
    }

    private nonisolated func discard(_ prepared: Prepared) {
        try? FileManager.default.removeItem(at: prepared.url)
    }
}

// MARK: - read by the app

public extension Vault {
    /// The thumbnail this Mac kept of a file's version `generation` (made where the file was in hand, sealed with this
    /// vault's key, in `directory`: ``DesktopVaultRegistry/thumbnailsURL(_:)``), opened and checked, at the kept size
    /// covering `pixels` (`PreviewContract.thumbnailSize(covering:)`); nil when there is none or it doesn't open. Reads
    /// only: nothing is made, kept or deleted. Blocks on the file and the keyring: call it through ``perform(_:)``.
    func keptThumbnail(in directory: URL, fileUID: String, generation: String, pixels: Int) -> Data? {
        let size = PreviewContract.thumbnailSize(covering: pixels)
        return ThumbnailCache(directory: directory).load(fileUID: fileUID, generation: generation, sealer: derivedSealer)?
            .images[size]
    }
}
