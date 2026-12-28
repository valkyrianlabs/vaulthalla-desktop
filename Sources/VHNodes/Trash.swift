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
        let bucket = keep.bucketSeconds > keep.seconds
            ? " What somebody replaces or deletes in the bucket itself is kept for \(time(keep.bucketSeconds)), whatever you choose." : ""
        if keep.seconds <= 0 { return "This vault has no trash: a deleted file is gone with the next sync." + bucket }
        return "A deleted or replaced file stays here for \(time(keep.seconds)), then it is gone for good." + bucket
    }

    /// How long files may stay: what the settings offer, and what is set now (with `vh`, to something else) among it.
    public static func choices(least: Int64 = 0, now: Int64?) -> [Int64] {
        let offered = [0, 1, 2, 12, 24, 3 * 24, 7 * 24, 30 * 24, 90 * 24, 365 * 24].map { $0 * hour }.filter { $0 >= least }
        return Set(offered + (now.map { [$0] } ?? [])).sorted()
    }

    public static func choice(_ seconds: Int64) -> String { seconds <= 0 ? "No trash" : time(seconds) }

    /// The same for the server's configuration: "2d", "24h", "90m", "off".
    public static func setting(_ seconds: Int64) -> String {
        if seconds <= 0 { return "off" }
        if seconds >= 2 * day, seconds % day == 0 { return "\(seconds / day)d" }
        return seconds % hour == 0 ? "\(seconds / hour)h" : "\(max(1, (seconds + 30) / 60))m"
    }

    public static func cause(_ item: WsModel.TrashItem) -> String {
        if item.cause == WsModel.TrashItem.Cause.sync { return "\(item.earlierContent ? "Replaced" : "Removed") by sync" }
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
        case Content.managed: ["The server in charge of this vault has it."]
        default: []
        }
        notes += item.conditions
        if item.earlierContent {
            notes.insert(item.file.map { "What this file held before it was replaced.\($0 == item.path ? "" : " The file is now \($0).")" }
                ?? "What this file held before it was replaced. The file itself is gone, so it comes back as a file of its own.", at: 0)
        } else if item.nameInUse { notes.append("Another file has its name now: it comes back beside it.") }
        return notes
    }

    /// Its file is still there: the content can go back into it.
    public static func canPutBack(_ item: WsModel.TrashItem) -> Bool { item.earlierContent && item.file != nil }

    /// What a restore did, for the person: the outcome first, then what isn't as they may expect.
    public static func outcome(_ files: [WsModel.TrashRestoreResult.File]) -> [String] {
        var lines: [String] = []
        for file in files where file.inPlace {
            lines.append("\(file.restoredTo ?? file.path) has its earlier content again. What it held until now is in the trash.")
        }
        let back = files.filter { $0.restoredTo != nil && !$0.inPlace }
        if !back.isEmpty { lines.append("Restored \(Self.files(Int64(back.count))).") }
        for file in back {
            if let place = file.restoredTo, place != file.path { lines.append("\(file.path) came back as \(place), because another file has its name.") }
            if file.archived != nil { lines.append("\(file.path) is archived: its content has to be fetched from the archive before it opens.") }
        }
        for file in files { if let error = file.error { lines.append("\(file.path): \(error)") } }
        return lines
    }
}
