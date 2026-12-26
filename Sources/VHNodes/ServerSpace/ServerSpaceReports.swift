public import Foundation
public import VHContract

// What the server said it would do (`fs.keep.set` and `fs.free` without `apply`) and what came of it, for one item or
// several as one. A price the server doesn't know stays unknown: the parts it does know are never shown as the whole.

private func amount(_ text: String?) -> Decimal? {
    text.flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
}

/// What keeping the items means: what the server has to download first, from where, at what price, and whether it fits.
public struct ServerKeepPlan: Hashable, Sendable {
    /// The files read from one bucket.
    public struct Source: Identifiable, Hashable, Sendable {
        public var bucket: String
        public var count: ServerSpaceCount
        /// nil: not known.
        public var cost: Decimal?

        public var id: String { bucket }
    }

    public var toFetch: ServerSpaceCount
    public var sources: [Source]
    public var currency: String?
    /// Why a price is missing, in the server's words.
    public var unpriced: String?
    /// What the vault may still store on the server.
    public var freeSpace: Int64
    public var archived: ServerSpaceCount
    public var unavailable: ServerSpaceCount

    /// nil without a report.
    public init?(_ reports: [WsModel.FsKeepSet]) {
        guard let free = reports.map(\.freeSpace).min() else { return nil }
        freeSpace = free
        toFetch = .sum(reports.map(\.toFetch))
        archived = .sum(reports.map(\.archived))
        unavailable = .sum(reports.map(\.unavailable))
        unpriced = reports.lazy.compactMap(\.unpriced).first { !$0.isEmpty }
        let currencies = Set(reports.compactMap(\.currency))
        currency = currencies.count == 1 ? currencies.first : nil
        var merged: [Source] = []
        for source in reports.flatMap(\.sources) {
            // Two currencies can't be added up.
            let cost = currencies.count > 1 ? nil : amount(source.cost)
            let count = ServerSpaceCount(files: source.files, bytes: source.bytes)
            if let index = merged.firstIndex(where: { $0.bucket == source.name }) {
                merged[index].count = merged[index].count + count
                merged[index].cost = merged[index].cost.flatMap { sum in cost.map { sum + $0 } }
            } else {
                merged.append(Source(bucket: source.name, count: count, cost: cost))
            }
        }
        sources = merged.sorted { $0.count.bytes > $1.count.bytes }
    }

    public var fits: Bool { toFetch.bytes <= freeSpace }
    public var needsDownload: Bool { toFetch.files > 0 }

    /// Whether the provider bills something the server could put a price on.
    public var isBilled: Bool { sources.contains { ($0.cost ?? 0) > 0 } }

    /// The button: it names what is downloaded.
    public var actionTitle: String {
        needsDownload ? "Download \(BucketText.size(toFetch.bytes)) and Keep" : "Keep on Server"
    }

    public var headline: String {
        if needsDownload { return "The server downloads \(BucketText.files(toFetch.files)), \(BucketText.size(toFetch.bytes))." }
        return archived.files > 0 || unavailable.files > 0
            ? "There is nothing the server can download now."
            : "Everything is on the server already. Nothing has to be downloaded."
    }

    /// nil when nothing has to be downloaded.
    public var spaceText: String? {
        guard needsDownload else { return nil }
        let room = BucketText.size(freeSpace)
        return fits ? "It fits: this vault may store \(room) more on the server."
            : "It doesn't fit: this vault may only store \(room) more on the server."
    }

    /// Files this can't bring to the server.
    public var notes: [String] {
        var notes: [String] = []
        if archived.files > 0 {
            let one = archived.files == 1
            notes.append("\(archived.text) \(one ? "is" : "are") archived in the cloud and \(one ? "isn't" : "aren't") downloaded. \(one ? "It has" : "They have") to be restored first, on the server: vh fs restore.")
        }
        if unavailable.files > 0 { notes.append("\(BucketText.files(unavailable.files)) can't be read from any bucket now.") }
        return notes
    }
}

/// What freeing the items means: what can go, what stays and why, and what the check itself downloads.
public struct ServerFreePlan: Hashable, Sendable {
    /// Whether copies that are only left archived may go. The report belongs to this answer.
    public var archivedOk: Bool
    public var onDisk: ServerSpaceCount
    public var goes: ServerSpaceCount
    public var stays: [ServerSpaceStay]
    /// Objects the server has to download once, because their bucket gives no checksum.
    public var readBack: ServerSpaceCount
    /// nil: not known.
    public var readBackCost: Decimal?
    public var currency: String?
    /// Of ``goes``: every other copy is archived.
    public var archivedOnly: ServerSpaceCount
    /// What opening one of those takes, in the server's words.
    public var archivedConditions: [String]

    public init?(_ reports: [WsModel.FsFree], archivedOk: Bool) {
        guard !reports.isEmpty else { return nil }
        self.archivedOk = archivedOk
        onDisk = .sum(reports.map(\.onDisk))
        goes = .sum(reports.map(\.goes))
        stays = ServerSpaceStay.merged(reports.flatMap(\.stays).map(ServerSpaceStay.init))
        readBack = .sum(reports.map(\.readBack))
        archivedOnly = .sum(reports.map(\.archivedOnly))
        let currencies = Set(reports.compactMap(\.currency))
        currency = currencies.count == 1 ? currencies.first : nil
        var cost: Decimal? = 0
        for report in reports where report.readBack.files > 0 {
            let part = currencies.count > 1 ? nil : amount(report.readBackCost)
            cost = cost.flatMap { sum in part.map { sum + $0 } }
        }
        readBackCost = cost
        var seen: Set<String> = []
        archivedConditions = reports.flatMap(\.archivedConditions).filter { seen.insert($0).inserted }
    }

    public var canFree: Bool { goes.files > 0 }

    public var actionTitle: String { canFree ? "Free \(BucketText.size(goes.bytes))" : "Free Space" }

    public var headline: String {
        if onDisk.files == 0 { return "None of it is on the server's disk." }
        if !canFree { return "Nothing can go now." }
        return "\(BucketText.files(goes.files)) can go: \(BucketText.size(goes.bytes)). Before a copy is deleted, the server makes sure the buckets have the file."
    }

    /// Whether there is something the choice about archived copies would change (or it was made already).
    public var offersArchived: Bool { archivedOk || stays.contains { $0.reason == WsModel.FsFree.Stay.Reason.archived } }

    /// Whether the person said enough: with archived copies the vault's name, exactly.
    public func isConfirmed(typed: String, vaultName: String) -> Bool { !archivedOk || typed == vaultName }
}

/// What "Only in the Bucket" means for the items: what may go now, what stays and why, and whether somebody has to agree
/// that archived copies are all that is left.
public struct ServerBucketOnlyPlan: Hashable, Sendable {
    struct Step: Hashable, Sendable {
        var path: String
        var asksArchived: Bool
    }

    /// The items that aren't set yet, or whose files wait for the agreement.
    var steps: [Step]
    public var files: ServerSpaceCount
    public var onDisk: ServerSpaceCount
    public var goes: ServerSpaceCount
    public var stays: [ServerSpaceStay]
    /// What opening an archived one takes, in the server's words.
    public var archivedConditions: [String]
    /// Who agreed to archived copies, and when (ISO 8601), for one item that is set.
    public var agreedBy: String?
    public var agreedAt: String?
    private var hasArchived: Bool

    /// nil without a report.
    public init?(_ reports: [WsModel.FsBucketOnlySet]) {
        guard !reports.isEmpty else { return nil }
        let open = reports.filter { report in
            !(LocalSetting(report.view) == .bucket && report.view.own == true && (!report.archived || report.view.archivedOk?.wrapped != nil))
        }
        steps = open.map { Step(path: $0.view.path, asksArchived: $0.archived) }
        files = .sum(reports.map(\.files))
        onDisk = .sum(reports.map(\.onDisk))
        goes = .sum(reports.map(\.goes))
        stays = ServerSpaceStay.merged(reports.flatMap(\.stays).map(ServerSpaceStay.init))
        var seen: Set<String> = []
        archivedConditions = open.flatMap(\.archivedConditions).filter { seen.insert($0).inserted }
        hasArchived = reports.contains(where: \.archived)
        if reports.count == 1, let given = reports[0].view.archivedOk?.wrapped {
            agreedBy = given.by
            agreedAt = given.at
        }
    }

    public var isSet: Bool { steps.isEmpty }
    /// Whether the person has to agree that opening a file takes a restore.
    public var needsConsent: Bool { steps.contains(where: \.asksArchived) }

    public static let consentTitle = "The only copies will be archived ones"
    public static let consentText = "Opening a file then needs a restore first. That takes hours, and the provider bills it."

    public var headline: String {
        if files.files == 0 { return "There are no files here yet." }
        if onDisk.files == 0 { return "None of it is on the server's disk now." }
        let here = "\(onDisk.text) \(onDisk.files == 1 ? "is" : "are") on the server now"
        if goes.files == onDisk.files { return "\(here)." }
        return goes.files > 0 ? "\(here), and \(goes.files.formatted()) of them can go with the next check." : "\(here), and can't go yet."
    }

    /// What becomes of a file somebody opens.
    public var afterOpening: String {
        "To open such a file later, the server downloads it again. It then stays there for \(hasArchived ? "a week" : "a day") before it goes."
    }

    /// With archived copies the vault's name, exactly.
    public func isConfirmed(typed: String, vaultName: String) -> Bool { !needsConsent || typed == vaultName }
}

/// Going back to what the vault does with its files, and what stays as it is.
public struct ServerVaultSettingPlan: Hashable, Sendable {
    struct Step: Hashable, Sendable {
        var path: String
        /// The setting is its own, so it is taken away. Not below a folder with a setting: that one would hold until the
        /// item has another, and files could leave the server.
        var clears: Bool
        var setting: LocalSetting
    }

    var steps: [Step]
    public var notes: [String]

    public init(_ views: [WsModel.FsKeepView]) {
        typealias Keeps = WsModel.FsKeepView.VaultKeeps
        steps = views.map { view in
            let hasOwn = view.own ?? (view.from == view.path)
            return Step(path: view.path, clears: hasOwn && (LocalSetting(view.above, kept: nil) ?? .vault) == .vault,
                        setting: LocalSetting(view))
        }
        let keeps = views.first?.vaultKeeps
        let keepsAll = keeps == Keeps.unlessSet || keeps == Keeps.everything
        notes = [keepsAll ? "This vault keeps its files on the server. From now on, no more files leave its disk here."
                 : "This vault keeps on the server what was used last. The files may leave its disk when you free space there, or when the vault's limit needs it."]
        var away = ServerSpaceCount.zero
        for view in views {
            away.files += max(0, view.files.files - view.onDisk.files)
            away.bytes += max(0, view.files.bytes - view.onDisk.bytes)
        }
        if keepsAll, away.files > 0 {
            let one = away.files == 1
            notes.append("\(away.text) \(one ? "is" : "are") only in the bucket by now and \(one ? "stays" : "stay") there: a sync doesn't download \(one ? "it" : "them") again. Choose Keep on Server to get \(one ? "it" : "them") back.")
        }
        var above: [String] = []
        for view in views {
            // An older server doesn't say what holds above a setting of its own.
            let from = view.above == nil ? (view.from == view.path ? nil : view.from) : view.aboveFrom?.wrapped
            let setting = view.above == nil ? LocalSetting(view) : LocalSetting(view.above, kept: nil) ?? .vault
            guard let from, setting != .vault, !above.contains(from) else { continue }
            above.append(from)
            let rest = from == "/" ? "The rest of the vault" : "The rest of “\(from)”"
            notes.append("\(rest) stays set to “\(setting.action.title)”.")
        }
        if views.contains(where: { !$0.below.isEmpty }) { notes.append("Items inside with a setting of their own keep it.") }
    }
}

// MARK: - Results

/// One item's end: the server's final report, or why there is none.
public struct ServerSpaceOutcome: Hashable, Sendable, Identifiable {
    public var path: String
    public var keep: WsModel.FsKeepSet?
    public var free: WsModel.FsFree?
    /// In plain words.
    public var error: String?

    public var id: String { path }

    var stopped: String? { keep?.stopped ?? free?.stopped }
    var hasReport: Bool { keep != nil || free != nil }

    init(path: String, keep: WsModel.FsKeepSet? = nil, free: WsModel.FsFree? = nil, error: String? = nil) {
        self.path = path
        self.keep = keep
        self.free = free
        self.error = error
    }
}

/// What came of a run, in sentences.
public struct ServerSpaceResult: Hashable, Sendable {
    public var lines: [String]
    /// What stayed on the server after freeing.
    public var stays: [ServerSpaceStay]
    /// Files or items it went wrong with, at most ``mostProblems``.
    public var problems: [String]

    static let mostProblems = 5

    /// `of`: how many items were chosen; the ones without an outcome were never started.
    public init(_ outcomes: [ServerSpaceOutcome], action: ServerSpaceAction, of total: Int) {
        lines = []
        stays = []
        problems = []
        switch action {
        case .keep: keep(outcomes.compactMap(\.keep))
        case .free: free(outcomes.compactMap(\.free))
        case .onlyInBucket, .vaultSetting: break
        }
        let failed = outcomes.filter { $0.error != nil }
        for outcome in failed.prefix(Self.mostProblems) {
            problems.append(total > 1 ? "\(outcome.path): \(outcome.error ?? "")" : outcome.error ?? "")
        }
        if failed.count > Self.mostProblems { problems.append("And \((failed.count - Self.mostProblems).formatted()) more.") }
        let rest = total - outcomes.count
        if rest > 0 { lines.append(rest == 1 ? "One item was not started." : "\(rest.formatted()) items were not started.") }
    }

    private mutating func keep(_ reports: [WsModel.FsKeepSet]) {
        guard !reports.isEmpty else { return }
        let fetched = ServerSpaceCount.sum(reports.map(\.fetched))
        let left = ServerSpaceCount.sum(reports.map(\.left))
        let failed = reports.reduce(0) { $0 + $1.failed }
        let missing = reports.contains { $0.archived.files > 0 || $0.unavailable.files > 0 }
        if reports.contains(where: \.set) {
            if fetched.files > 0 {
                lines.append("\(left.files > 0 || failed > 0 ? "" : "Done. ")The server downloaded \(BucketText.files(fetched.files)), \(BucketText.size(fetched.bytes)).")
            } else if left.files > 0 || failed > 0 || missing {
                lines.append("The setting is made.")
            } else {
                lines.append("Done. Everything is on the server and stays there.")
            }
        }
        if let stopped = reports.lazy.compactMap(\.stopped).first { lines.append(Self.early(stopped)) }
        if left.files > 0 {
            lines.append("\(left.text) still \(left.files == 1 ? "has" : "have") to be downloaded. Choose Keep on Server again to go on.")
        }
        if failed > 0 {
            lines.append("\(BucketText.files(failed)) couldn't be downloaded.")
            problems += reports.flatMap(\.failures).prefix(Self.mostProblems).map { "\($0.path): \($0.error)" }
        }
    }

    private mutating func free(_ reports: [WsModel.FsFree]) {
        guard !reports.isEmpty else { return }
        let freed = ServerSpaceCount.sum(reports.map(\.freed))
        lines.append(freed.files == 0 ? "Nothing was freed."
            : "Freed \(BucketText.size(freed.bytes)). \(BucketText.files(freed.files)) \(freed.files == 1 ? "is" : "are") no longer on the server's disk.")
        if let stopped = reports.lazy.compactMap(\.stopped).first {
            let left = reports.reduce(0) { $0 + $1.left }
            lines.append(Self.early(stopped)
                + (left > 0 ? " \(BucketText.files(left)) \(left == 1 ? "was" : "were") not looked at." : ""))
        }
        stays = ServerSpaceStay.merged(reports.flatMap(\.stays).map(ServerSpaceStay.init))
    }

    private static func early(_ why: String) -> String {
        "It ended early: \(why.hasSuffix(".") ? String(why.dropLast()) : why)."
    }
}
