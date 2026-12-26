import Foundation
public import VHContract
public import VHTransport

/// Where a file of an S3 vault is: on the server, and what each bucket has of it (`fs.metadata`, from what the server
/// recorded; no bucket is asked).
public struct FileWhereabouts: Hashable, Sendable {
    public enum Tone: Hashable, Sendable { case good, plain, info, warning, bad }

    public struct Place: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var text: String
        public var tone: Tone
    }

    public var places: [Place]

    /// nil where the server says nothing about it (a local vault, a folder, an older server).
    public init?(_ entry: WsModel.FsEntryBase) {
        guard let onServer = entry.onDisk else { return nil }
        let setting = LocalSetting(entry.localSetting, kept: entry.kept)
        let here = switch (onServer, setting) {
        case (true, .keep): "Yes, kept"
        case (true, .bucket): "Yes, for now"
        case (true, _): "Yes"
        case (false, .keep): "No, though it is to be kept"
        case (false, _): "No"
        }
        places = [Place(id: "server", name: "On the server", text: here, tone: onServer ? .good : .plain)]
        for copy in entry.remotes ?? [] {
            let (text, tone) = Self.state(copy)
            places.append(Place(id: "bucket-\(copy.id)", name: "Bucket “\(copy.name)”", text: text, tone: tone))
        }
    }

    /// Under the places of a file that is to leave the server and hasn't: why, from `fs.keep.show`.
    public static func leavingNote(_ view: WsModel.FsKeepView?) -> String {
        let start = "It is set to “Only in the Bucket” and leaves the server by itself"
        guard let stay = view?.stays?.first else { return "\(start) once the buckets are proven to have it." }
        return "\(start). For now it stays: \(ServerSpaceStay(stay).text)."
    }

    /// A state this version doesn't know is shown as the server named it, never as up to date.
    static func state(_ copy: WsModel.FsRemoteCopy) -> (String, Tone) {
        typealias State = WsModel.FsRemoteCopy.State
        typealias Archive = WsModel.FsRemoteCopy.Archive
        switch copy.state {
        case State.current:
            switch copy.archive {
            case nil, Archive.readable, Archive.restored: return ("Up to date", .good)
            case Archive.archived: return ("Up to date, archived", .info)
            case Archive.restoring: return ("Up to date, being restored", .info)
            case let other?: return ("Up to date, \(other.replacingOccurrences(of: "_", with: " "))", .info)
            }
        case State.behind: return ("Has an older version", .warning)
        case State.pending: return ("Not uploaded yet", .info)
        case State.missing: return ("Missing", .bad)
        default: return (copy.state.isEmpty ? "Unknown" : copy.state.replacingOccurrences(of: "_", with: " "), .plain)
        }
    }
}

/// Opening or downloading files that are only in the buckets. The server checks a file as a whole, so it downloads all of
/// it before it sends the first byte, and the provider may bill that.
public enum BucketFetch {
    /// Above this the person is asked first; the console's limit.
    public static let askAbove: Int64 = 100 * 1024 * 1024

    public static func asks(_ bytes: Int64) -> Bool { bytes > askAbove }

    /// The file's bytes when the server has to get them first; nil when it has them.
    public static func bytes(of item: FileItem) -> Int64? { item.isInBucketsOnly ? item.size ?? 0 : nil }

    public static func waiting(_ bytes: Int64) -> String {
        "The server is downloading this file from a bucket (\(BucketText.size(bytes))). It opens once the whole file is there. If you close this, the download goes on."
    }

    /// A line in Transfers.
    public static func transferNote(_ bytes: Int64) -> String {
        "The server gets \(BucketText.size(bytes)) from a bucket first."
    }

    public static let notThereTitle = "This file isn't on the server"
    public static let openAction = "Get It and Open"
    public static let playAction = "Get It and Play"

    /// In place of a preview, while moving from file to file: nothing is downloaded for looking around.
    public static func previewNote(_ bytes: Int64) -> String {
        "It is in the vault's buckets only (\(BucketText.size(bytes))). Close this preview and open it with Space to have the server download it."
    }

    /// The same among several selected files.
    public static let selectOnlyThis = "This file is in the vault's buckets only. Select it alone and press Space to have the server download it."

    /// In place of a photo's or video's details, which the server reads from the file.
    public static let noDetails = "The server reads these from the file, which is in the buckets only."

    public static func openQuestion(_ bytes: Int64) -> String {
        "It is in the vault's buckets only. To open it, the server downloads the whole file first (\(BucketText.size(bytes))). That can take a while, and the provider may charge for it."
    }

    public static func downloadTitle(files: Int64) -> String {
        files == 1 ? "This file isn't on the server" : "\(BucketText.files(files)) aren't on the server"
    }

    public static func downloadQuestion(_ count: ServerSpaceCount) -> String {
        let one = count.files == 1
        return "\(one ? "It is" : "They are") in the vault's buckets only. The server downloads \(BucketText.size(count.bytes)) from there before it can send \(one ? "it" : "them") to this Mac. That can take a while, and the provider may charge for it."
    }
}

/// What to do with the server's answer about a file's thumbnail (`/preview/batch`). A thumbnail the server has ready is
/// free. Any other picture of a file that is only in the buckets would make it download the file first, and looking at
/// a folder must never do that.
public enum ThumbnailStep: Hashable, Sendable {
    case fetch(size: Int)
    /// The server is rendering it.
    case askAgain
    /// None. `isFinal`: until the file changes.
    case none(isFinal: Bool)

    public init(_ answer: VaultLanes.ThumbnailAnswer?, asked size: Int, inBucketsOnly: Bool) {
        let status = answer?.status ?? .error
        guard inBucketsOnly else {
            switch status {
            // `error`: the batch couldn't say; the image request answers for itself.
            case .ready, .error: self = .fetch(size: size)
            case .queued: self = .askAgain
            case .missing, .unsupported, .failed: self = .none(isFinal: true)
            }
            return
        }
        switch status {
        // Only the size the server says it has.
        case .ready: self = answer?.size.map { .fetch(size: $0) } ?? .none(isFinal: false)
        case .queued: self = .askAgain
        case .error: self = .none(isFinal: false)
        case .missing, .unsupported, .failed: self = .none(isFinal: true)
        }
    }
}
