public import Foundation
public import Observation
public import VHContract
public import VHTransport

/// What somebody changed in a vault's bucket without Vaulthalla, and what the server kept of it (`sync.outside.*`), in
/// words. The same wording as the web console (web/src/models/outside.ts): facts first; the friendly line comes only with
/// small events, never with a large loss or a deadline.
public enum OutsideText {
    public typealias Event = WsModel.OutsideEvent
    public typealias File = WsModel.OutsideFiles.File
    public typealias Decision = Ws.Sync.Outside.Decide.Payload.Decision

    static func files(_ number: Int64) -> String { TrashText.files(number) }
    static func were(_ number: Int64) -> String { number == 1 ? "was" : "were" }
    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .decimal)) }

    static func list(_ parts: [String]) -> String {
        parts.count < 2 ? parts.first ?? "" : parts.dropLast().joined(separator: ", ") + " and " + (parts.last ?? "")
    }

    public static func headline(_ event: Event) -> String {
        let what = event.deleted == event.files ? "\(files(event.files)) \(were(event.files)) deleted in this bucket"
            : "\(files(event.files)) changed in this bucket"
        guard event.large else { return "\(what), and it wasn’t us." }
        let share = event.share.map { " That is \(max(1, Int64($0.rounded())))% of this vault." } ?? ""
        return "\(what), not through Vaulthalla.\(share)"
    }

    /// What the headline leaves out, what is kept, and for how long.
    public static func facts(_ event: Event) -> String {
        [kinds(event), kept(event), until(event)].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func kinds(_ event: Event) -> String {
        var parts: [String] = []
        if event.changed > 0 { parts.append("\(event.changed.formatted()) \(event.changed == 1 ? "has" : "have") new content") }
        if event.deleted > 0 { parts.append("\(event.deleted.formatted()) \(were(event.deleted)) deleted") }
        if event.both > 0 { parts.append("\(event.both.formatted()) \(were(event.both)) changed here as well, and the later version won") }
        return parts.count > 1 || event.both > 0 ? "\(list(parts))." : ""
    }

    static func kept(_ event: Event) -> String {
        if event.keptFiles <= 0 { return "There is no earlier version of them on this server." }
        let which = event.keptFiles == 1 ? "your version"
            : event.keptFiles < event.files ? "your versions of \(files(event.keptFiles))" : "your versions"
        return event.large ? "Y\(which.dropFirst()) \(event.keptFiles == 1 ? "is" : "are") still here: \(size(event.keptBytes))."
            : "We followed along and kept \(which): \(size(event.keptBytes))."
    }

    static func until(_ event: Event) -> String {
        if event.keptFiles <= 0 { return "" }
        if event.held { return "They stay until somebody decides, as asked, or until this server needs the room." }
        if event.endsAt == nil { return "They stay until you decide, or until this server needs the room." }
        return "That is more than the \(size(event.limitBytes)) this server keeps for such changes, so they can’t stay for good."
    }

    /// Files without a version to come back to, and why.
    public static func missing(_ event: Event) -> [String] {
        var lines: [String] = []
        if event.notHere > 0 { lines.append("\(files(event.notHere)) \(were(event.notHere)) only in the bucket, so there was nothing here to keep.") }
        if event.notFetched > 0 {
            lines.append("The bucket’s version of \(files(event.notFetched)) could not be kept. Yours is the later one and stayed.")
        }
        if event.letGo > 0 {
            lines.append("\(event.letGo == 1 ? "One of your versions" : "\(event.letGo.formatted()) of your versions") had to make room. The bucket’s version stands there.")
        }
        return lines
    }

    /// Said before anybody decides: what keeping them longer takes, and what the trash can't take after "Keep the Changes".
    public static func room(_ event: Event) -> String {
        guard event.keptFiles > 0 else { return "" }
        var lines: [String] = []
        if event.endsAt != nil, event.canHold, let free = event.freeBytes {
            lines.append("Kept until you decide, they take \(size(event.keptBytes)) on this server. It has \(size(free)) free.")
        }
        if event.mayDecide, let room = event.trashRoomBytes {
            lines.append(room == 0 ? "The trash has no room for your versions: if you keep the changes, they are gone."
                : "The trash can take only \(size(room)) of the \(size(event.keptBytes)): if you keep the changes, the rest is gone.")
        }
        return lines.joined(separator: " ")
    }

    public static func isPressing(_ event: Event) -> Bool { event.large || event.endsAt != nil }

    static let jabs = ["Going around Vaulthalla works, but it’s a bit of a tightrope.",
                       "The back door works, too. The front door has a safety net.",
                       "We don’t mind. A postcard next time would be nice."]
    public static func jab(_ event: Event) -> String? {
        isPressing(event) ? nil : jabs[Int(event.id % Int64(jabs.count))]
    }

    /// "Decide today before 14:02. After that they are gone."; nil while nothing ends.
    public static func deadline(_ event: Event, clock: ServerClock, now: Date = .now, calendar: Calendar = .current) -> String? {
        guard let endsAt = event.endsAt, event.keptFiles > 0 else { return nil }
        let end = clock.date(endsAt)
        let time = end.formatted(Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone))
        let day = calendar.isDate(end, inSameDayAs: now) ? "today"
            : calendar.date(byAdding: .day, value: 1, to: now).map { calendar.isDate(end, inSameDayAs: $0) } == true ? "tomorrow"
            : "on " + end.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
        return "Decide \(day) before \(time). After that they are gone."
    }

    public static func what(_ file: File) -> String {
        switch file.what {
        case File.What.deleted: "Deleted"
        case File.What.both: "Changed on both sides"
        default: "New content"
        }
    }

    public static func note(_ file: File) -> String? {
        let ours = file.now == File.Now.server
        return switch file.state {
        case File.State.notHere: "Only the bucket had it: nothing here to keep."
        case File.State.notFetched: "Yours is the later one and stayed. The bucket’s could not be kept."
        case File.State.letGo: ours ? "Yours is the later one and stayed. The bucket’s had to make room." : "Your version had to make room."
        default:
            ours ? "Yours is the later one and stayed. The bucket’s is kept as well."
                : file.inBetween > 0 ? "\(file.inBetween.formatted()) more \(file.inBetween == 1 ? "version" : "versions") from the bucket in between."
                : nil
        }
    }

    /// Whether the file's own row offers the bucket's version: the one from here won.
    public static func canTakeTheBuckets(_ file: File) -> Bool { file.now == File.Now.server && file.state == File.State.kept }

    public static func advice(vault: String, events: Int64) -> String {
        "The bucket of \(vault) was changed without Vaulthalla \(events.formatted()) times in the last 30 days. If another program fills it, Keep Remote fits better than Automatic; if only Vaulthalla should write there, Keep Local does."
    }

    static func outcome(_ decision: Decision, done: Int64, same: Int64, errors: [WsModel.OutsideResult.Error]) -> [String] {
        var lines: [String] = []
        let changed = done - same
        if changed > 0 {
            let what = switch decision {
            case .keep: "the change stays. Your versions are in the trash now, as far as they fit there."
            case .mine: "your version is back. What it replaced is in the trash."
            case .theirs: "now the bucket’s version. What it replaced is in the trash."
            }
            lines.append("\(files(changed)): \(what)")
        }
        if same > 0 { lines.append("\(files(same)) \(same == 1 ? "stays as it is" : "stay as they are"): this server has no other version.") }
        lines += errors.prefix(5).map { "\($0.path): \($0.error)" }
        if errors.count > 5 { lines.append("\(files(Int64(errors.count - 5))) more could not be decided.") }
        return lines
    }
}

/// Decides what was changed outside Vaulthalla. One at a time; a server that needs longer than one answer is asked again
/// for the rest, and its question about a large upload is asked once, for the whole.
@MainActor
@Observable
public final class OutsideDecider {
    public typealias Decision = OutsideText.Decision

    /// The server's own question (what is uploaded, and its price), waiting for the person.
    public struct Question: Identifiable, Hashable {
        public var id: Int64 { eventID }
        public let eventID: Int64
        public let ids: [Int64]?
        public let decision: Decision
        public let message: String
    }

    public var question: Question?
    /// The event something runs for.
    public private(set) var running: Int64?
    public private(set) var error: WsError?
    /// What the last decision came to.
    public private(set) var outcome: [String] = []

    @ObservationIgnored private let queries: NodeQueries
    private static let stale = ["sync.outside", "trash", "fs.dir", "fs.list"]

    public init(queries: NodeQueries) { self.queries = queries }

    /// `ids` nil: every file of the event.
    public func decide(_ eventID: Int64, ids: [Int64]? = nil, _ decision: Decision, confirmed: Bool = false) async {
        guard running == nil else { return }
        running = eventID
        defer { running = nil }
        question = nil
        error = nil
        outcome = []
        var left = ids
        var done: Int64 = 0
        var same: Int64 = 0
        var errors: [WsModel.OutsideResult.Error] = []
        var isFirst = true
        while true {
            let result = await queries.perform(Ws.Sync.Outside.Decide.self, .init(
                eventID: eventID, ids: left.map { .value($0) }, decision: decision, confirm: .value(confirmed || !isFirst)),
                                               invalidating: Self.stale)
            switch result {
            case .needsConfirmation(let request):
                question = .init(eventID: eventID, ids: ids, decision: decision, message: request.message)
                return
            case .failure(let failure):
                error = failure
            case .success(let answer):
                done += answer.result.files
                same += answer.result.noVersion
                // All of an event tries again what failed before; a list of files goes on with the rest.
                errors = left == nil ? answer.result.errors : errors + answer.result.errors
                if answer.result.left > 0, answer.result.files > 0 {
                    left = left.map { Array($0.suffix(Int(answer.result.left))) }
                    isFirst = false
                    continue
                }
            }
            break
        }
        outcome = OutsideText.outcome(decision, done: done, same: same, errors: errors)
    }

    public func accept(_ question: Question) async {
        await decide(question.eventID, ids: question.ids, question.decision, confirmed: true)
    }

    public func hold(_ eventID: Int64) async {
        guard running == nil else { return }
        running = eventID
        defer { running = nil }
        error = nil
        outcome = []
        switch await queries.perform(Ws.Sync.Outside.Hold.self, .init(eventID: eventID), invalidating: ["sync.outside"]) {
        case .success: outcome = ["Your versions stay until you decide, or until this server needs the room."]
        case .failure(let failure): error = failure
        case .needsConfirmation: break
        }
    }
}
