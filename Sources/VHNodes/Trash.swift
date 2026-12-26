import Foundation
public import VHContract

/// A vault's trash on a server (`trash.*`), in words: how long files wait there, and what bringing one back takes. The
/// same wording as the web console (web/src/models/trash.ts).
public enum TrashText {
    static let hour: Int64 = 3600
    static let day: Int64 = 24 * hour

    static func count(_ number: Int64, _ one: String) -> String { "\(number.formatted()) \(one)\(number == 1 ? "" : "s")" }

    public static func files(_ number: Int64) -> String { count(number, "file") }

    /// "7 days", "12 hours", "90 minutes".
    public static func time(_ seconds: Int64) -> String {
        if seconds <= 0 { return "no time" }
        if seconds >= 2 * day, seconds % day == 0 { return count(seconds / day, "day") }
        if seconds % hour == 0 { return count(seconds / hour, "hour") }
        return count(max(1, (seconds + 30) / 60), "minute")
    }

    /// How long a file still has, rounded down: never more than it has. nil where another server ends its time.
    public static func left(_ seconds: Int64?) -> String? {
        guard let seconds else { return nil }
        if seconds <= 0 { return "Goes with the next sync" }
        if seconds < 60 { return "Under a minute left" }
        if seconds < hour { return "\(count(seconds / 60, "minute")) left" }
        if seconds < 2 * day { return "\(count(seconds / hour, "hour")) left" }
        return "\(count(seconds / day, "day")) left"
    }

    /// Under the window's title.
    public static func about(_ keep: WsModel.TrashKeep) -> String {
        if let managed = keep.managedBy { return "\(managed)." }
        if keep.seconds <= 0 { return "This vault has no trash: a deleted file is gone with the next sync." }
        return "A deleted or replaced file stays here for \(time(keep.seconds)), then it is gone for good."
    }

    /// Before deleting: what can still be undone. nil: the server can't say (an older one).
    public static func beforeDeleting(_ keep: WsModel.TrashKeep?) -> String? {
        guard let keep else { return nil }
        if keep.managedBy != nil { return "Deleted files wait in the trash of the server in charge of this vault." }
        if keep.seconds <= 0 { return "This vault has no trash, so this can't be undone." }
        return "Deleted files can be restored from the trash for \(time(keep.seconds))."
    }

    public static func cause(_ item: WsModel.TrashItem) -> String {
        if item.cause == WsModel.TrashItem.Cause.sync { return "Removed by sync" }
        let what = item.cause == WsModel.TrashItem.Cause.replaced ? "Replaced" : "Deleted"
        return item.trashedBy.map { "\(what) by \($0)" } ?? what
    }

    /// What a restore takes, one sentence each. Empty when the content is simply on the server.
    public static func notes(_ item: WsModel.TrashItem) -> [String] {
        typealias Content = WsModel.TrashItem.Content
        let bucket = item.bucket.map { "the bucket “\($0)”" } ?? "the bucket"
        var notes: [String] = switch item.content {
        case Content.here: []
        case Content.bucket: ["Only in \(bucket): restoring downloads it\(item.cost.map { ", about \($0)" } ?? "")."]
        case Content.archived: ["Archived in \(bucket): the file comes back at once, but its content has to be fetched from the archive before it opens."]
        default: ["Its content is gone."]
        }
        notes += item.conditions
        if item.nameInUse { notes.append("Another file has its name now: it comes back beside it.") }
        return notes
    }

    public static func canRestore(_ item: WsModel.TrashItem) -> Bool { item.content != WsModel.TrashItem.Content.gone }

    /// What a restore did, for the person: the outcome first, then what isn't as they may expect.
    public static func outcome(_ files: [WsModel.TrashRestoreResult.File]) -> [String] {
        var lines: [String] = []
        let back = files.filter { $0.restoredTo != nil }
        if !back.isEmpty { lines.append("Restored \(Self.files(Int64(back.count))).") }
        for file in back {
            if let place = file.restoredTo, place != file.path { lines.append("\(file.path) came back as \(place), because another file has its name.") }
            if file.archived != nil { lines.append("\(file.path) is archived: its content has to be fetched from the archive before it opens.") }
        }
        for file in files { if let error = file.error { lines.append("\(file.path): \(error)") } }
        return lines
    }
}
