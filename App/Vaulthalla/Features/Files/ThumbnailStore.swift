import AppKit
import Foundation
import VHNodes
import VHPreview
import VHTransport

/// Browser thumbnails, the way the web console fetches them (web/src/features/files/thumbnails.ts): only for files on
/// screen whose plan says a thumbnail exists, readiness first through `/preview/batch` (at most 100 per request), then
/// the image from `/preview?size=`. Files the node is still rendering are asked again with backoff; `failed`,
/// `unsupported` and `missing` are final. Images are kept in memory, least recently used dropped first.
///
/// RAW photos and videos need nothing more than the plan flag: a node that renders them (server #544/#545: RAW
/// previews, video posters) says `thumbnail: true` and serves them like images; one without the media helper answers
/// `unsupported`/`failed`, and the cell keeps its icon. No cell shows a spinner: until an image arrives it is the icon,
/// and polling that gives up leaves it so (a later scroll asks again).
///
/// A file that is only in the vault's buckets gets the thumbnail the server has ready, and nothing else
/// (``ThumbnailStep``): any other picture would make the server download the file.
final class ThumbnailStore {
    /// Thumbnails kept in memory (the gallery's large renders keep far fewer).
    let capacity: Int
    /// Called with the keys whose images arrived so the visible cells can redraw.
    var onChange: (Set<String>) -> Void = { _ in }

    private let lanes: any FileLaneService
    private var images: [String: (image: NSImage, used: UInt64)] = [:]
    private var tick: UInt64 = 0
    /// Answers that won't change (no thumbnail), so they're not asked again.
    private var settled: Set<String> = []
    private var inflight: Set<String> = []
    private var visible: Set<String> = []
    private var owner: ObjectIdentifier?
    private var wanted: [String: (item: FileItem, vaultID: Int64, size: Int)] = [:]
    private var debounce: Task<Void, Never>?
    private let maxPolls = 12

    init(lanes: any FileLaneService, capacity: Int = 600) {
        self.lanes = lanes
        self.capacity = capacity
    }

    static func key(_ item: FileItem, vaultID: Int64, size: Int) -> String {
        // A large picture of a file that isn't on the server is only its thumbnail: asked for again once it is there.
        let stand = item.isInBucketsOnly && size > PreviewContract.thumbnailSizes[PreviewContract.thumbnailSizes.count - 1]
        return "\(vaultID)\u{1F}\(item.contentSignature)\u{1F}\(size)\(stand ? "\u{1F}thumbnail" : "")"
    }

    /// "No thumbnail" for a file that isn't on the server says nothing about it once it is there.
    private static func settledKey(_ key: String, _ item: FileItem) -> String {
        item.isInBucketsOnly ? key + "\u{1F}absent" : key
    }

    /// The cached thumbnail, if any (marks it recently used).
    func image(for item: FileItem, vaultID: Int64, size: Int, reusingSize: Int? = nil) -> NSImage? {
        var key = Self.key(item, vaultID: vaultID, size: size)
        if images[key] == nil, let reusingSize {
            key = Self.key(item, vaultID: vaultID, size: reusingSize)
        }
        guard var cached = images[key] else { return nil }
        tick += 1
        cached.used = tick
        images[key] = cached
        return cached.image
    }

    /// The files now on screen. Asks for the missing ones after a short pause (scrolling settles first).
    func want(_ items: some Collection<FileItem>, vaultID: Int64, size: Int, reusingSize: Int? = nil,
              owner: ObjectIdentifier) {
        self.owner = owner
        visible.removeAll(keepingCapacity: true)
        wanted.removeAll(keepingCapacity: true)
        for item in items where item.hasThumbnail {
            let key = Self.key(item, vaultID: vaultID, size: size)
            visible.insert(key)
            guard !settled.contains(Self.settledKey(key, item)), !inflight.contains(key),
                  image(for: item, vaultID: vaultID, size: size, reusingSize: reusingSize) == nil else { continue }
            wanted[key] = (item, vaultID, size)
        }
        debounce?.cancel()
        guard !wanted.isEmpty else { return }
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    /// Only the view that reported the current viewport can clear it during a view switch.
    func stop(_ owner: ObjectIdentifier) {
        guard self.owner == owner else { return }
        self.owner = nil
        visible.removeAll()
        wanted.removeAll()
        debounce?.cancel()
    }

    private func flush() {
        let pending = wanted
        wanted = [:]
        // One batch request per vault and size, at most 100 files each.
        let groups = Dictionary(grouping: pending) { "\($0.value.vaultID)/\($0.value.size)" }
        for group in groups.values {
            let entries = group.map { (key: $0.key, item: $0.value.item) }
            guard let first = group.first?.value else { continue }
            for start in stride(from: 0, to: entries.count, by: 100) {
                let slice = Array(entries[start..<min(start + 100, entries.count)])
                for entry in slice { inflight.insert(entry.key) }
                Task { await ask(slice, vaultID: first.vaultID, size: first.size, attempt: 0) }
            }
        }
    }

    private func ask(_ entries: [(key: String, item: FileItem)], vaultID: Int64, size: Int, attempt: Int) async {
        let entries = entries.filter { entry in
            if visible.contains(entry.key) { return true }
            inflight.remove(entry.key)
            return false
        }
        guard !entries.isEmpty else { return }
        let statuses: [String: VaultLanes.ThumbnailAnswer]
        do {
            statuses = try await lanes.thumbnailStatus(
                vaultID: vaultID, items: entries.map { .init(key: $0.key, path: $0.item.path.rawValue) }, size: size)
        } catch {
            // The lanes aren't reachable now: let a later scroll ask again.
            for entry in entries { inflight.remove(entry.key) }
            return
        }
        var requeue: [(key: String, item: FileItem)] = []
        for entry in entries {
            guard visible.contains(entry.key) else {
                inflight.remove(entry.key)
                continue
            }
            switch ThumbnailStep(statuses[entry.key], asked: size, inBucketsOnly: entry.item.isInBucketsOnly) {
            case .fetch(let image):
                // URLSession keeps the requests to a few connections.
                Task { await fetch(entry, vaultID: vaultID, size: size, image: image, attempt: attempt) }
            case .askAgain:
                requeue.append(entry)
            case .none(let isFinal):
                if isFinal { settled.insert(Self.settledKey(entry.key, entry.item)) }
                inflight.remove(entry.key)
            }
        }
        guard !requeue.isEmpty else { return }
        guard attempt < maxPolls else {
            for entry in requeue { inflight.remove(entry.key) }
            return
        }
        try? await Task.sleep(for: .milliseconds(min(5000, 250 << attempt)))
        await ask(requeue, vaultID: vaultID, size: size, attempt: attempt + 1)
    }

    /// `image`: the size to fetch, the asked one unless the server has only its thumbnail.
    private func fetch(_ entry: (key: String, item: FileItem), vaultID: Int64, size: Int, image pixels: Int,
                       attempt: Int) async {
        guard visible.contains(entry.key) else {
            inflight.remove(entry.key)
            return
        }
        do {
            let data = try await lanes.thumbnail(vaultID: vaultID, path: entry.item.path.rawValue, size: pixels)
            inflight.remove(entry.key)
            guard let image = NSImage(data: data) else {
                settled.insert(Self.settledKey(entry.key, entry.item))
                return
            }
            store(image, for: entry.key)
            onChange([entry.key])
        } catch {
            // 202: the node is still making it (a video poster, a RAW preview); ask for its status again, as for
            // `queued`. Never final: settling it would keep the icon for good.
            if case .status(202, _) = error, attempt < maxPolls {
                try? await Task.sleep(for: .milliseconds(min(5000, 250 << attempt)))
                await ask([entry], vaultID: vaultID, size: size, attempt: attempt + 1)
                return
            }
            inflight.remove(entry.key)
            if !error.isPreviewPending { settled.insert(Self.settledKey(entry.key, entry.item)) }
        }
    }

    private func store(_ image: NSImage, for key: String) {
        tick += 1
        images[key] = (image, tick)
        guard images.count > capacity else { return }
        // Drop the least recently used tenth in one pass.
        let drop = images.sorted { $0.value.used < $1.value.used }.prefix(capacity / 10)
        for (key, _) in drop { images[key] = nil }
    }

    /// Forgets everything (the node's identity changed, or the workspace closed).
    func removeAll() {
        images.removeAll()
        settled.removeAll()
    }
}
