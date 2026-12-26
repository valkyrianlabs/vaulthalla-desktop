import Foundation
public import VHContract
public import VHTransport

// Which files of an S3 vault stay on the server's disk (server: ops/FsLocal.hpp, design/storage/several-buckets.md §5):
// "Keep on Server", "Only in the Bucket", "Free Server Space", the server's jobs, and the vault's limit. The web console's localSpace.ts is
// the reference for the rules and the words. This is about the server's disk. Finder's "Keep Downloaded" is about this
// Mac's, and the two never decide for each other.

extension NodeQueries {
    /// Whether the node can keep and free files of an S3 vault as background jobs. Any other node (and one that hasn't
    /// said what it has) shows nothing of it.
    public var managesServerSpace: Bool { supports(command: .fsLocalJobGet) == .yes }
}

/// Where the files at a path are to be (the server's `local_setting`). The nearest one at or above a file holds.
public enum LocalSetting: String, Hashable, Sendable {
    /// No exception: what the vault does with its files.
    case vault
    /// Always on the server's disk.
    case keep
    /// Uploaded, proven to be in the buckets, and then taken off the server's disk.
    case bucket

    init?(_ setting: String?, kept: Bool?) {
        // A server without the third choice only says `kept`.
        if let setting { self.init(rawValue: setting) } else if let kept { self = kept ? .keep : .vault } else { return nil }
    }

    init(_ view: WsModel.FsKeepView) { self = LocalSetting(view.setting, kept: view.kept) ?? .vault }

    public var action: ServerSpaceAction {
        switch self {
        case .vault: .vaultSetting
        case .keep: .keep
        case .bucket: .onlyInBucket
        }
    }
}

/// What a person can do about files and the server's disk: choose one of the three settings, or free the space once.
public enum ServerSpaceAction: String, CaseIterable, Identifiable, Hashable, Sendable {
    case vaultSetting, keep, onlyInBucket, free

    public var id: Self { self }

    /// The menu item.
    public var title: String {
        switch self {
        case .vaultSetting: "The Vault's Setting"
        case .keep: "Keep on Server"
        case .onlyInBucket: "Only in the Bucket"
        case .free: "Free Server Space"
        }
    }

    public var symbol: String {
        switch self {
        case .vaultSetting: "internaldrive"
        case .keep: ServerMark.kept.symbol
        case .onlyInBucket: ServerMark.onlyInBucket.symbol
        case .free: "externaldrive.badge.minus"
        }
    }

    /// The most items one run takes, one after the other. More are better chosen as their folder.
    public static let mostItems = 100
    public static let tooMany = "Choose at most \(mostItems) items at a time, or the folder they are in."
    static let nothingChosen = "Choose a file or folder first."

    public func sheetTitle(_ names: [String]) -> String {
        let what = names.count == 1 ? "“\(names[0])”" : "\(names.count.formatted()) items"
        return switch self {
        case .vaultSetting: "Use the vault's setting for \(what)?"
        case .keep: "Keep \(what) on the server?"
        case .onlyInBucket: "Keep \(what) only in the bucket?"
        case .free: "Free the server's disk of \(what)?"
        }
    }

    public var explanation: String {
        switch self {
        case .vaultSetting: "Nothing is deleted or downloaded now, and nothing changes on this Mac."
        case .keep: "Kept files are always on the server's disk, so they open at once. They stay in the vault's buckets as well. Nothing changes on this Mac."
        case .onlyInBucket: "Files are uploaded like everything else in the vault, also those added later. Once the vault's buckets are proven to have a file, it leaves the server's disk by itself. Nothing changes on this Mac."
        case .free: "The files stay in the vault and in its buckets. Opening one later downloads it to the server again. Nothing changes on this Mac."
        }
    }
}

/// What the menus offer for some items.
public struct ServerSpaceMenu: Hashable, Sendable {
    /// One choice among these.
    public var settings: [ServerSpaceAction] = []
    /// The one every item has; nil when they differ.
    public var current: ServerSpaceAction?
    public var offersFree = false

    public var isEmpty: Bool { settings.isEmpty }

    /// The server says the setting (an older one `kept`) of every item of a vault where one counts, so an item without it
    /// (another vault, an older server, a link) offers nothing.
    public init(for items: [FileItem]) {
        let all = items.map(\.localSetting)
        guard !items.isEmpty, !all.contains(nil), !items.contains(where: \.isSymlink) else { return }
        settings = [.vaultSetting, .keep]
        if items.allSatisfy({ $0.entry.localSetting != nil }) { settings.append(.onlyInBucket) }
        current = Set(all).count == 1 ? all[0]?.action : nil
        // A vault that keeps its files doesn't say `kept`: there only what is set to go can be freed.
        offersFree = items.contains { item in
            item.entry.kept.map { !$0 && !item.isInBucketsOnly } ?? (item.entry.leaving == true)
        }
    }
}

/// The mark beside a name in the file browser: nothing for an ordinary file that is on the server.
public enum ServerMark: Hashable, Sendable {
    /// The server's disk doesn't have it: opening it downloads it from a bucket first.
    case inBucketsOnly
    /// Set to "Only in the Bucket", and nothing of it is on the server's disk.
    case onlyInBucket
    /// Set to that, and it (or something in the folder) is still on the server's disk.
    case leaving
    /// A setting keeps it on the server's disk.
    case kept

    public var symbol: String {
        switch self {
        case .inBucketsOnly, .onlyInBucket: "icloud"
        case .leaving: "icloud.and.arrow.up"
        case .kept: "internaldrive.fill"
        }
    }

    public var label: String {
        switch self {
        case .inBucketsOnly: "In the buckets only, not on the server"
        case .onlyInBucket: "Only in the bucket"
        case .leaving: "Set to “Only in the Bucket”, still on the server"
        case .kept: "Kept on the server"
        }
    }
}

extension FileItem {
    /// That it isn't there matters more than that it should be: opening it takes a download.
    public var serverMark: ServerMark? {
        if !isDirectory, entry.onDisk == false { return .inBucketsOnly }
        return switch localSetting {
        case .bucket: entry.leaving == true ? .leaving : .onlyInBucket
        case .keep: .kept
        case .vault, nil: nil
        }
    }

    /// nil where no setting counts, or it is one this version doesn't know.
    public var localSetting: LocalSetting? { LocalSetting(entry.localSetting, kept: entry.kept) }

    /// It leaves the server's disk by itself, so what is shown of it changes without anybody doing something.
    public var isLeavingServer: Bool { serverMark == .leaving }

    /// A file whose content the server would have to download from a bucket first.
    public var isInBucketsOnly: Bool { serverMark == .inBucketsOnly }

    /// What a screen reader says: the name, then the mark.
    public var accessibilityName: String { serverMark.map { "\(name), \($0.label)" } ?? name }
}

/// Files and their bytes, as the server counts them.
public struct ServerSpaceCount: Hashable, Sendable {
    public var files: Int64
    public var bytes: Int64

    public static let zero = ServerSpaceCount(files: 0, bytes: 0)

    public init(files: Int64, bytes: Int64) {
        self.files = files
        self.bytes = bytes
    }

    public init(_ count: WsModel.FsFileCount) { self.init(files: count.files, bytes: count.bytes) }

    static func + (a: Self, b: Self) -> Self { .init(files: a.files + b.files, bytes: a.bytes + b.bytes) }

    static func sum(_ counts: some Sequence<WsModel.FsFileCount>) -> Self { counts.reduce(.zero) { $0 + .init($1) } }

    /// "188 files (16 GB)".
    public var text: String { BucketText.files(files, bytes) }
}

// MARK: - Why a file stays

/// Why files stay on the server's disk, in plain words. A reason without words here keeps the server's own.
public enum ServerSpaceReason {
    /// A sentence without its full stop, on its own or after "stays:". `bucket` is the one it is about, if one.
    public static func text(_ reason: String, bucket: String?, server: String? = nil) -> String {
        if let known = words(reason, bucket.map { "Bucket “\($0)”" } ?? "A bucket") { return known }
        guard let server, let first = server.first else { return "It has to stay for now" }
        return first.uppercased() + server.dropFirst()
    }

    static func words(_ reason: String, _ bucket: String) -> String? {
        switch reason {
        case "not_cache": "This vault keeps its files on the server"
        case "readable_names": "The bucket holds the files under their own names, where other programs can change them"
        case "mirrored": "This vault is mirrored with another server, which needs the files on this one"
        case "local_versioning": "Earlier versions of files are kept on the server"
        case "buckets_changing": "A bucket of this vault is being added, removed or converted"
        case "key_rotation": "The vault's key is being changed"
        case "kept": "Kept on the server by a setting"
        case "unfinished_upload": "Still being uploaded"
        case "open": "Open right now"
        case "conflict": "A sync conflict is waiting for a decision"
        case "version_backlog": "Earlier versions are still being sent to the bucket"
        case "not_uploaded": "\(bucket) doesn't have the current content yet"
        case "bucket_filling": "\(bucket) is still being filled"
        case "bucket_paused": "\(bucket) is paused"
        case "bucket_restricted": "Access to \(bucket == "A bucket" ? "a bucket" : bucket) is restricted"
        case "not_published": "\(bucket)'s own list of the vault's files isn't up to date yet"
        case "archived": "Every copy in the buckets is archived, so opening one would take hours"
        case "archived_not_agreed": "Every copy in the buckets is archived, and nobody agreed to that yet. Choose Only in the Bucket again to do so"
        case "changed_in_bucket": "The copy in \(inside(bucket)) is gone, or isn't what was stored"
        case "unproven": "The copy in \(inside(bucket)) couldn't be checked"
        case "unreachable": "\(bucket) can't be reached now"
        case "budget": "The vault's cost limit leaves no room to check the buckets"
        case "snapshot": "A snapshot or an earlier version uses the same data, so freeing it gains nothing"
        case "damaged": "The copy on the server is damaged"
        case "opened_lately": "Opened or downloaded lately, so it stays a while"
        case "previews": "Its preview is still being made"
        case "changed": "Changed while it was being checked"
        case "busy": "The vault is busy with something else"
        default: nil
        }
    }

    private static func inside(_ bucket: String) -> String { bucket.prefix(1).lowercased() + bucket.dropFirst() }

    /// These hold until somebody changes the vault. The others pass by themselves.
    static let lasting: Set<String> = ["not_cache", "readable_names", "mirrored", "local_versioning"]

    /// Why nothing in the vault can be freed, as a whole sentence for its settings.
    public static func nothingCanGo(_ reason: String, server: String? = nil) -> String {
        switch reason {
        case "not_cache":
            "This vault always keeps all of its files on the server. Only a vault with the sync strategy “Cache” can leave some in its buckets."
        case "readable_names":
            "Files can't leave the server: the bucket holds them under their own names, where other programs can change or delete them."
        case "mirrored":
            "Files can't leave the server: the vault is mirrored with another server, which needs them here."
        case "local_versioning":
            "Files can't leave the server while it keeps earlier versions of them (Recovery)."
        default:
            "Nothing can be freed now: \(inside(text(reason, bucket: nil, server: server)))."
        }
    }
}

/// Files that stay for one reason, with the bucket it is about.
public struct ServerSpaceStay: Identifiable, Hashable, Sendable {
    public var reason: String
    public var bucket: String?
    public var text: String
    public var count: ServerSpaceCount
    /// The first few.
    public var paths: [String]

    public var id: String { "\(reason)|\(bucket ?? "")" }

    init(reason: String, bucket: String? = nil, server: String? = nil, files: Int64, bytes: Int64, paths: [String] = []) {
        self.reason = reason
        self.bucket = bucket
        text = ServerSpaceReason.text(reason, bucket: bucket, server: server)
        count = .init(files: files, bytes: bytes)
        self.paths = paths
    }

    init(_ stay: WsModel.FsFree.Stay) {
        self.init(reason: stay.reason, bucket: stay.remote, server: stay.text, files: stay.files, bytes: stay.bytes, paths: stay.paths)
    }

    init(_ stay: WsModel.FsBucketOnlySet.Stay) {
        self.init(reason: stay.reason, bucket: stay.remote, server: stay.text, files: stay.files, bytes: stay.bytes, paths: stay.paths)
    }

    init(_ stay: WsModel.FsKeepView.Stay) {
        self.init(reason: stay.reason, bucket: stay.remote, server: stay.text, files: stay.files, bytes: stay.bytes, paths: stay.paths)
    }

    /// The stays of several reports as one list, the largest first.
    static func merged(_ stays: [ServerSpaceStay]) -> [ServerSpaceStay] {
        var merged: [ServerSpaceStay] = []
        for next in stays {
            if let index = merged.firstIndex(where: { $0.id == next.id }) {
                merged[index].count = merged[index].count + next.count
                merged[index].paths = Array((merged[index].paths + next.paths).prefix(20))
            } else {
                merged.append(next)
            }
        }
        return merged.sorted { ($0.count.bytes, $0.count.files) > ($1.count.bytes, $1.count.files) }
    }
}

// MARK: - Refusals

/// Why the server refused something about its disk, in plain words. Every other code keeps the server's sentence.
public enum ServerSpaceRefusal {
    /// Codes any command may answer. Their sentence is the server's, which names what it is about.
    static let generalCodes: Set<String> = ["denied", "invalid", "not_found", "conflict", "unauthorized"]

    public static func text(_ error: WsError) -> String {
        // The server's sentence names what of this vault is in the way.
        guard let code = error.code, code != "bucket_only_unavailable", let words = words(code) else { return error.message }
        return code == "not_releasable" ? "\(words) \(error.message)" : words
    }

    static func words(_ code: String) -> String? {
        switch code {
        case "fetch_no_space":
            "The files don't fit on the server: this vault may not store that much more there. Free some space, or raise the vault's quota."
        case "local_job_running":
            "The server is already downloading or freeing files of this vault. It does one at a time. Try again when that has ended."
        case "local_job_not_running":
            "That has ended already."
        case "not_releasable":
            "Nothing here can leave the server's disk now."
        case "bucket_only_unavailable":
            "Files of this vault can't be only in the bucket."
        case "archived_only":
            "The other copies of some files are all archived. Check the report again and say whether these may go too."
        default: nil
        }
    }
}
