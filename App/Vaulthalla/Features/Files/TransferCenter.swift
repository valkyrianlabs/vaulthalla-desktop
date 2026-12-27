import AppKit
import Foundation
import Observation
import Synchronization
import UniformTypeIdentifiers
import VHNodes
import VHTransport

/// The node's transfers for the Transfers panel: downloads and uploads with their progress, cancel, retry and errors
/// in plain words. Bytes go over the device listener's HTTP lanes (``FileLaneService``), never ws.
///
/// Main-actor state; each transfer runs in its own task. At most ``concurrency`` run at once, the rest wait
/// (``TransferSlots``). An upload waiting for its external drive holds no slot: the others go on, and it takes the
/// next free one when the drive is back.
///
/// On a node with resumable uploads each upload keeps an id its progress is persisted under: Retry resumes it from
/// what the node holds, quitting suspends it (``suspendAll()``) and the next launch carries on
/// (``restorePending()``); Cancel and clearing a failed upload give it up on the node.
@Observable
final class TransferCenter {
    enum Kind { case download, upload }

    enum Status: Equatable {
        case queued
        case running
        /// An upload whose external drive is away, named here ("“Photos”"); it resumes when the drive is back.
        case waitingForDrive(String)
        case done
        case failed(String)
        case cancelled

        var isActive: Bool {
            switch self {
            case .queued, .running, .waitingForDrive: true
            case .done, .failed, .cancelled: false
            }
        }
    }

    struct Item: Identifiable {
        let id = UUID()
        let kind: Kind
        var title: String
        /// Where it goes or comes from ("to Photos").
        var target: String
        /// Why a running transfer isn't moving: an upload before it tries again (a dropped connection, a busy node), a
        /// download while the server gets the file from a bucket. nil while it moves.
        var waiting: String?
        var status: Status = .queued
        var bytesDone: Int64 = 0
        var bytesTotal: Int64?
        var filesDone = 0
        var filesTotal = 1
        let startedAt = Date.now
        var finishedAt: Date?
        /// Where a finished download is, for "Show in Finder".
        var destination: URL?
        /// What an upload did about names that were taken, when nobody was asked. Shown once it is done.
        var note: String?

        /// The row's detail line: the target, and while the transfer waits, why.
        var detail: String {
            guard status == .running, let waiting else { return target }
            return "\(target) · \(waiting)"
        }

        var fraction: Double? {
            guard let total = bytesTotal, total > 0 else { return nil }
            return min(1, Double(bytesDone) / Double(total))
        }
    }

    private(set) var items: [Item] = []
    var isPanelShown = false

    @ObservationIgnored let concurrency = 3
    @ObservationIgnored private let lanes: any FileLaneService
    @ObservationIgnored private var slots: TransferSlots!
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// How a running upload's cancel is meant: give up, or suspend for the next launch.
    @ObservationIgnored private var controls: [UUID: UploadControl] = [:]
    /// What each transfer does, kept so a failed or cancelled one can run again.
    @ObservationIgnored private var jobs: [UUID: Job] = [:]
    /// Callers waiting for a transfer to settle (a Finder drop's file promise).
    @ObservationIgnored private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Called after an upload changed folders of a vault, so their listings refresh.
    @ObservationIgnored var onFoldersChanged: (Int64, Set<String>) -> Void = { _, _ in }

    /// Called after a download made the server get a file from a bucket, so its listing refreshes.
    @ObservationIgnored var onServerHasFile: (Int64) -> Void = { _ in }

    private enum Job {
        /// `fromBucket`: the bytes the server has to get from a bucket before it can send the file; nil when it has it.
        case download(vaultID: Int64, path: String, isDirectory: Bool, to: URL, fromBucket: Int64?)
        /// `upload`: the id the upload's progress is persisted under (resumable nodes).
        case upload(files: [VaultLanes.UploadFile], vaultID: Int64, into: String, upload: UUID)
    }

    init(lanes: any FileLaneService) {
        self.lanes = lanes
        slots = TransferSlots(limit: concurrency) { [weak self] id in
            guard let self, let job = jobs[id] else { return }
            start(id, job)
        } changed: { [weak self] id, phase in
            self?.update(id) {
                switch phase {
                case .queued: $0.status = .queued
                case .running: $0.status = .running
                case .waitingForDrive(let volume): $0.status = .waitingForDrive(volume.displayName)
                }
            }
        }
    }

    var activeCount: Int { items.count(where: { $0.status.isActive }) }
    var failedCount: Int { items.count(where: { if case .failed = $0.status { true } else { false } }) }

    /// Overall progress of what is running, for the toolbar button.
    var overallFraction: Double? {
        let active = items.filter { $0.status.isActive }
        let total = active.compactMap(\.bytesTotal).reduce(0, +)
        guard !active.isEmpty, total > 0 else { return nil }
        return min(1, Double(active.reduce(0) { $0 + $1.bytesDone }) / Double(total))
    }

    // MARK: Starting

    /// Downloads `item` into the folder `folder` (a folder as `<name>.zip`), not replacing anything already there.
    func download(_ item: FileItem, vaultID: Int64, into folder: URL) {
        let name = Self.downloadName(for: item)
        let destination = Self.freeURL(in: folder, name: name)
        enqueue(.download(vaultID: vaultID, path: item.path.rawValue, isDirectory: item.isDirectory, to: destination,
                          fromBucket: BucketFetch.bytes(of: item)),
                kind: .download, title: name, detail: "to \(folder.lastPathComponent)", total: item.size)
    }

    /// Downloads `item` to exactly `destination` (a save panel's choice, or a Finder drop) and returns when it has
    /// settled; true when the file is there.
    @discardableResult
    func download(_ item: FileItem, vaultID: Int64, to destination: URL) async -> Bool {
        let id = enqueue(.download(vaultID: vaultID, path: item.path.rawValue, isDirectory: item.isDirectory,
                                   to: destination, fromBucket: BucketFetch.bytes(of: item)),
                         kind: .download, title: destination.lastPathComponent,
                         detail: "to \(destination.deletingLastPathComponent().lastPathComponent)", total: item.size)
        if items.first(where: { $0.id == id })?.status.isActive == true {
            await withCheckedContinuation { continuation in waiters[id, default: []].append(continuation) }
        }
        return items.first { $0.id == id }?.status == .done
    }

    /// Uploads local files into `folder` of the vault (the node's upload sessions, split as the web does).
    func upload(_ files: [VaultLanes.UploadFile], vaultID: Int64, into folder: VaultPath, folderName: String,
                note: String? = nil) {
        guard !files.isEmpty else { return }
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        let title = files.count == 1 ? (files[0].relativePath as NSString).lastPathComponent : "\(files.count) files"
        let id = enqueue(.upload(files: files, vaultID: vaultID, into: folder.rawValue, upload: UUID()), kind: .upload,
                         title: title, detail: "to \(folderName)", total: total)
        update(id) {
            $0.filesTotal = files.count
            $0.note = note
        }
        isPanelShown = true
    }

    /// Queues the uploads an earlier run persisted and didn't finish; each resumes from what the node holds.
    func restorePending() {
        let lanes = lanes
        Task { [weak self] in
            let records = await lanes.pendingUploads()
            guard let self else { return }
            let known = Set(jobs.values.compactMap { job -> UUID? in
                if case .upload(_, _, _, let upload) = job { upload } else { nil }
            })
            for record in records where !known.contains(record.id) {
                let files = record.files.map {
                    let replaces: String? = if case .replace(let version) = $0.precondition { version } else { nil }
                    return VaultLanes.UploadFile(source: $0.source, relativePath: $0.relativePath, size: $0.size,
                                                 mimeType: $0.mimeType, replaces: replaces)
                }
                let title = files.count == 1 ? (files[0].relativePath as NSString).lastPathComponent : "\(files.count) files"
                let folder = VaultPath(normalizing: record.directory)
                let id = enqueue(.upload(files: files, vaultID: record.vaultID, into: record.directory, upload: record.id),
                                 kind: .upload, title: title,
                                 detail: "to \(folder.isRoot ? "the vault" : folder.name) (resumed)", total: record.totalBytes)
                update(id) {
                    $0.filesTotal = files.count
                    $0.bytesDone = record.storedBytes
                }
            }
        }
    }

    @discardableResult
    private func enqueue(_ job: Job, kind: Kind, title: String, detail: String, total: Int64?) -> UUID {
        var item = Item(kind: kind, title: title, target: detail)
        item.bytesTotal = total
        if case .download(_, _, _, let destination, _) = job { item.destination = destination }
        items.insert(item, at: 0)
        jobs[item.id] = job
        trim()
        slots.enqueue(item.id)
        return item.id
    }

    // MARK: Control

    func cancel(_ id: UUID) {
        if let task = tasks[id] {
            task.cancel()
        } else if items.first(where: { $0.id == id })?.status == .queued {
            update(id) {
                $0.status = .cancelled
                $0.finishedAt = .now
            }
            slots.finished(id)
            settle(id)
        }
    }

    private func settle(_ id: UUID) {
        for waiter in waiters.removeValue(forKey: id) ?? [] { waiter.resume() }
    }

    func cancelAll() {
        for item in items where item.status.isActive { cancel(item.id) }
    }

    /// Stops everything because the app quits: downloads are cancelled, uploads suspended (their sessions and
    /// persisted progress stay, and the next launch resumes them).
    func suspendAll() {
        for item in items where item.status.isActive {
            if item.kind == .upload, let control = controls[item.id] {
                // Running, or waiting for its drive or for a slot to resume in.
                control.suspend()
            } else if item.kind == .upload {
                // Not started in this run: its record (if any) stays for the next one.
                continue
            }
            cancel(item.id)
        }
    }

    func retry(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), !items[index].status.isActive,
              jobs[id] != nil
        else { return }
        items[index].status = .queued
        items[index].waiting = nil
        items[index].bytesDone = 0
        items[index].filesDone = 0
        items[index].finishedAt = nil
        slots.enqueue(id)
    }

    func clearFinished() {
        let finished = items.filter { !$0.status.isActive }.map(\.id)
        items.removeAll { !$0.status.isActive }
        for id in finished { forget(id) }
    }

    /// Drops a finished transfer's job; an upload kept for resuming is given up on the node.
    private func forget(_ id: UUID) {
        if case .upload(_, _, _, let upload)? = jobs[id] {
            let lanes = lanes
            Task { await lanes.discardUpload(upload) }
        }
        jobs[id] = nil
        slots.forget(id)
    }

    func showInFinder(_ id: UUID) {
        guard let url = items.first(where: { $0.id == id })?.destination,
              FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Whether an upload is running or waiting. Quitting suspends them (``suspendAll()``): on a node with resumable
    /// uploads they carry on at the next launch, elsewhere they start over when retried.
    var hasActiveUploads: Bool {
        items.contains { $0.kind == .upload && $0.status.isActive }
    }

    // MARK: Running

    private func start(_ id: UUID, _ job: Job) {
        let throttle = ProgressThrottle()
        let lanes = lanes
        let slots = slots!
        let control = UploadControl { volume in
            await slots.waitForDrive(id, volume, until: Self.waitUntilReachable)
        }
        controls[id] = control
        tasks[id] = Task { [weak self] in
            let outcome: Result<Set<String>, TransferError>
            switch job {
            case .download(let vaultID, let path, let isDirectory, let destination, let fromBucket):
                if let fromBucket {
                    self?.update(id) { $0.waiting = BucketFetch.transferNote(fromBucket) }
                }
                do throws(TransferError) {
                    let length = try await lanes.download(
                        vaultID: vaultID, path: path, isDirectory: isDirectory, to: destination
                    ) { done, total in
                        guard throttle.allow() else { return }
                        Task { @MainActor in
                            self?.update(id) {
                                $0.bytesDone = done
                                if done > 0 { $0.waiting = nil }
                                if let total { $0.bytesTotal = total }
                            }
                        }
                    }
                    self?.update(id) {
                        $0.bytesDone = length
                        $0.bytesTotal = length
                        $0.filesDone = 1
                    }
                    if fromBucket != nil { self?.onServerHasFile(vaultID) }
                    outcome = .success([])
                } catch {
                    outcome = .failure(error)
                }
            case .upload(let files, let vaultID, let folder, let upload):
                do throws(TransferError) {
                    let touched = try await lanes.upload(files, vaultID: vaultID, into: folder, id: upload,
                                                         control: control) { progress in
                        // A report that starts or ends a wait always gets through.
                        guard throttle.allow(waiting: progress.waiting != nil) || progress.files == files.count
                        else { return }
                        Task { @MainActor in
                            self?.update(id) {
                                $0.bytesDone = progress.bytes
                                $0.filesDone = progress.files
                                $0.waiting = progress.waiting?.message
                            }
                        }
                    }
                    self?.onFoldersChanged(vaultID, touched)
                    outcome = .success(touched)
                } catch {
                    // Some sessions may have finished before the failure: their folders changed.
                    self?.onFoldersChanged(vaultID, [folder])
                    outcome = .failure(error)
                }
            }
            self?.finish(id, outcome)
        }
    }

    /// Returns once the upload's drive is mounted and its file can be read again, looking at every mount and unmount
    /// (a drive being pulled may still be listed while its files stop answering) and every few seconds; returns
    /// early when the task is cancelled.
    nonisolated private static func waitUntilReachable(_ volume: UploadSourceVolume) async {
        let center = NSWorkspace.shared.notificationCenter
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observers = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification].map {
            center.addObserver(forName: $0, object: nil, queue: nil) { _ in continuation.yield(()) }
        }
        let ticker = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                continuation.yield(())
            }
        }
        defer {
            ticker.cancel()
            continuation.finish()
            for observer in observers { center.removeObserver(observer) }
        }
        if volume.isReachable() { return }
        for await _ in changes where volume.isReachable() { return }
    }

    private func finish(_ id: UUID, _ outcome: Result<Set<String>, TransferError>) {
        tasks[id] = nil
        controls[id] = nil
        update(id) { item in
            item.finishedAt = .now
            item.waiting = nil
            switch outcome {
            case .success:
                item.status = .done
                if let total = item.bytesTotal { item.bytesDone = total }
                item.filesDone = item.filesTotal
            case .failure(.cancelled):
                item.status = .cancelled
            case .failure(let error):
                item.status = .failed(error.message)
                isPanelShown = true
            }
        }
        settle(id)
        slots.finished(id)
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    /// Keeps the 50 most recent, dropping finished ones first.
    private func trim() {
        while items.count > 50, let index = items.lastIndex(where: { !$0.status.isActive }) {
            forget(items[index].id)
            items.remove(at: index)
        }
    }

    // MARK: Names

    /// A folder downloads as the node's ZIP.
    nonisolated static func downloadName(for item: FileItem) -> String {
        item.isDirectory ? "\(item.name).zip" : item.name
    }

    /// `name` in `folder`, or Finder's "name 2.ext" when that is taken.
    static func freeURL(in folder: URL, name: String) -> URL {
        let manager = FileManager.default
        let existing = Set((try? manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
        let free = VaultPath.uniqueName(name, taken: existing, isDirectory: false)
        return folder.appending(path: free, directoryHint: .notDirectory)
    }
}

/// Lets a progress report through at most every 100 ms (reports arrive from the transfer's queue), except one whose
/// `waiting` differs from the last one let through: the start and end of a wait are never dropped.
nonisolated final class ProgressThrottle: Sendable {
    private let last = Mutex<(at: ContinuousClock.Instant?, waiting: Bool)>((nil, false))

    func allow(waiting: Bool = false) -> Bool {
        let now = ContinuousClock.now
        return last.withLock { last in
            if waiting == last.waiting, let previous = last.at, now - previous < .milliseconds(100) { return false }
            last = (now, waiting)
            return true
        }
    }
}

// MARK: - Local files

/// Turns files and folders from Finder (a drop, the Upload panel) into upload items, keeping folder structure
/// ("Photos/2026/a.jpg"). Runs off the main actor: a dropped folder can hold many files.
nonisolated enum LocalFiles {
    static func uploadItems(from urls: [URL]) async -> [VaultLanes.UploadFile] {
        await Task.detached(priority: .userInitiated) { collect(urls) }.value
    }

    static func collect(_ urls: [URL]) -> [VaultLanes.UploadFile] {
        var files: [VaultLanes.UploadFile] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentTypeKey, .isSymbolicLinkKey]
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                let base = url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
                guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys,
                                                                  options: [.skipsPackageDescendants]) else { continue }
                for case let child as URL in walker {
                    guard let item = file(child, relativeTo: base) else { continue }
                    files.append(item)
                }
            } else if let item = file(url, relativeTo: url.deletingLastPathComponent().standardizedFileURL
                .path(percentEncoded: false)) {
                files.append(item)
            }
        }
        return files
    }

    private static func file(_ url: URL, relativeTo base: String) -> VaultLanes.UploadFile? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]),
              values.isRegularFile == true
        else { return nil }
        let path = url.standardizedFileURL.path(percentEncoded: false)
        var relative = path.hasPrefix(base) ? String(path.dropFirst(base.count)) : url.lastPathComponent
        while relative.hasPrefix("/") { relative.removeFirst() }
        // Finder's metadata files never go up.
        if url.lastPathComponent == ".DS_Store" { return nil }
        return VaultLanes.UploadFile(source: url, relativePath: relative, size: Int64(values.fileSize ?? 0),
                                     mimeType: values.contentType?.preferredMIMEType)
    }
}
