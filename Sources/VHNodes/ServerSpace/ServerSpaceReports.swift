public import Foundation
public import VHContract

// What the server said it would do (`fs.keep.set`, `fs.free` and `fs.store.set` without `apply`) and what came of it, for one item or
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

    /// The same for "Store on Disk".
    public var storeTitle: String {
        needsDownload ? "Download \(BucketText.size(toFetch.bytes))" : ServerSpaceAction.disk.title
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
        stays = ServerSpaceStay.merged(reports.flatMap(\.stays))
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

/// Taking back "keep": what is still kept afterwards.
public struct ServerStopKeepingPlan: Hashable, Sendable {
    struct Step: Hashable, Sendable {
        var path: String
        /// The setting is its own, so it is taken away.
        var clears: Bool
    }

    var steps: [Step]
    public var notes: [String]

    public init(_ views: [WsModel.FsKeepView]) {
        steps = views.map { Step(path: $0.path, clears: $0.from == $0.path) }
        var above: [String] = []
        for view in views where view.kept {
            if let from = view.from, from != view.path, !above.contains(from) { above.append(from) }
        }
        notes = above.map { $0 == "/" ? "The rest of the vault is still kept." : "The rest of “\($0)” is still kept." }
        if views.contains(where: { $0.below.contains(where: \.keep) }) {
            notes.append("Items inside with a setting of their own are still kept.")
        }
    }
}

/// What "Store in Cloud" means for what is at the top of a hybrid vault: said once, briefly, before it is done. The files
/// leave by themselves afterwards, so there is no job to watch.
public struct ServerCloudPlan: Hashable, Sendable {
    struct Step: Hashable, Sendable {
        var path: String
        /// The bucket archives the files, so the server wants to hear that this is known.
        var isArchived: Bool
    }

    /// The items that aren't stored in the cloud yet, or whose files wait for somebody to agree to archived copies.
    var steps: [Step]
    /// Of those.
    public var files: ServerSpaceCount
    public var buckets: [String]
    /// Of downloading all of it once; nil: not known.
    public var readCost: Decimal?
    public var currency: String?
    /// What opening an archived one takes, in the server's words.
    public var archivedConditions: [String]
    /// What stays until somebody changes something. What passes by itself needs no word before.
    public var lasting: [ServerSpaceStay]
    /// Once all of it is stored in the cloud: what is still on the server, and why.
    public var onDisk: ServerSpaceCount
    public var stays: [ServerSpaceStay]
    /// Who agreed to archived copies, and when (ISO 8601), for one item that is set.
    public var agreedBy: String?
    public var agreedAt: String?

    /// nil without a report.
    public init?(_ reports: [WsModel.FsStoreInCloud]) {
        guard let first = reports.first else { return nil }
        let open = reports.filter { report in
            report.view.store?.wrapped != WsModel.FsKeepView.Store.cloud || (report.archived && report.view.archivedOk?.wrapped == nil)
        }
        steps = open.map { Step(path: $0.view.path, isArchived: $0.archived) }
        files = .sum(open.map(\.files))
        buckets = first.buckets
        let currencies = Set(open.compactMap(\.currency))
        currency = currencies.count == 1 ? currencies.first : nil
        var cost: Decimal? = currencies.count > 1 ? nil : 0
        for report in open where report.files.files > 0 {
            cost = cost.flatMap { sum in amount(report.readCost).map { sum + $0 } }
        }
        readCost = cost
        var seen: Set<String> = []
        archivedConditions = open.flatMap(\.archivedConditions).filter { seen.insert($0).inserted }
        lasting = Self.merged(open) { $0.waits != true && $0.reason != "archived_not_agreed" }
        onDisk = .sum(reports.map(\.onDisk))
        stays = Self.merged(reports) { _ in true }
        if reports.count == 1, let given = first.view.archivedOk?.wrapped {
            agreedBy = given.by
            agreedAt = given.at
        }
    }

    private static func merged(_ reports: [WsModel.FsStoreInCloud],
                               where keep: (WsModel.FsStoreInCloud.Stay) -> Bool) -> [ServerSpaceStay] {
        ServerSpaceStay.merged(reports.flatMap(\.stays).filter(keep).map {
            .init(reason: $0.reason, text: $0.text, remote: $0.remote, files: $0.files, bytes: $0.bytes, paths: $0.paths)
        })
    }

    public var isSet: Bool { steps.isEmpty }
    public var isArchived: Bool { steps.contains(where: \.isArchived) }

    /// `folder`: a folder is among them, so files can still come.
    public func headline(folder: Bool) -> String {
        let names = buckets.map { "“\($0)”" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        let where_ = "the \(buckets.count == 1 ? "bucket" : "buckets") \(names) \(buckets.count == 1 ? "has" : "have")"
        guard files.files > 0 else {
            return folder ? "What you put into it is uploaded, and leaves the server once \(where_) it. The only copy is then at the provider."
                : "There is nothing in it to store."
        }
        let one = files.files == 1
        return "\(files.text) \(one ? "leaves" : "leave") the server once \(where_) \(one ? "it" : "them"). The only copy is then at the provider."
    }

    /// nil while there is nothing to download again. `price` puts an amount in words ("about $0.23").
    public func costText(_ price: (Decimal, String?) -> String) -> String? {
        guard files.files > 0 else { return nil }
        guard let readCost else { return "What it costs to download it again isn't known." }
        return readCost > 0 ? "Downloading all of it again costs \(price(readCost, currency))."
            : "The provider doesn't charge for downloading it again."
    }

    public static let archivedTitle = "The files are archived there"
    public static let archivedText = "Opening one takes a restore first, which lasts hours and is billed."

    /// What is still on the server of something that is stored in the cloud already.
    public var leftText: String {
        guard onDisk.files > 0 else { return "None of it is on the server." }
        let one = onDisk.files == 1
        return "\(onDisk.text) \(one ? "is" : "are") still on the server and \(one ? "leaves by itself" : "leave by themselves")\(stays.isEmpty ? "." : ", but for now:")"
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
        case .keep, .disk: keep(outcomes.compactMap(\.keep), again: action.title)
        case .free: free(outcomes.compactMap(\.free))
        case .stopKeeping, .cloud: break
        }
        let failed = outcomes.filter { $0.error != nil }
        for outcome in failed.prefix(Self.mostProblems) {
            problems.append(total > 1 ? "\(outcome.path): \(outcome.error ?? "")" : outcome.error ?? "")
        }
        if failed.count > Self.mostProblems { problems.append("And \((failed.count - Self.mostProblems).formatted()) more.") }
        let rest = total - outcomes.count
        if rest > 0 { lines.append(rest == 1 ? "One item was not started." : "\(rest.formatted()) items were not started.") }
    }

    private mutating func keep(_ reports: [WsModel.FsKeepSet], again: String) {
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
            lines.append("\(left.text) still \(left.files == 1 ? "has" : "have") to be downloaded. Choose \(again) again to go on.")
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
        stays = ServerSpaceStay.merged(reports.flatMap(\.stays))
    }

    private static func early(_ why: String) -> String {
        "It ended early: \(why.hasSuffix(".") ? String(why.dropLast()) : why)."
    }
}
