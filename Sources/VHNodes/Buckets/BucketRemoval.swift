public import Foundation
public import VHContract

// Taking one of several buckets out of a vault (`vault.remote.remove`), in two steps: the server's report, which
// changes nothing and asks no bucket, then the vault's name typed and a person's approval
// (``BucketCommands/remove(_:signer:context:)``). The bucket and everything in it stay as they are.

/// What the person chose in the Remove sheet; both start off.
public struct BucketRemovalChoices: Hashable, Sendable {
    /// Download what only this bucket has to the server first (its provider bills that).
    public var fetchFirst = false
    /// Accept that some files are left only as archived copies.
    public var archivedOk = false

    public init(fetchFirst: Bool = false, archivedOk: Bool = false) {
        self.fetchFirst = fetchFirst
        self.archivedOk = archivedOk
    }

    /// Asks for the report only: no `confirm`, so nothing starts.
    public func reportPayload(vaultID: Int64, bucketID: Int64) -> Ws.Vault.Remote.Remove.Payload {
        .init(vaultID: vaultID, remoteID: .value(bucketID), fetchFirst: fetchFirst, archivedOk: archivedOk)
    }
}

public enum BucketRemovalText {
    /// How a vault leaves its last bucket.
    public static let lastBucket = "To move the vault off its last bucket, detach it in the web console or with vh vault remote detach. The vault then keeps all its files on the server."

    public static let sheet = "The vault stops using this bucket and keeps its other ones. The bucket and everything in it stay as they are."

    public static let billing = "The provider keeps billing the bucket until you empty it there. Only an empty bucket can be added to the vault again. Removing it asks for your approval on this Mac."
}

/// Something in the way of removing a bucket, and what the person can do about it.
public struct BucketRemovalProblem: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        case onlyCopy, unreadable, trash, versions, noSpace, archived
        /// A blocker without words here, by its position in the server's list.
        case other(Int)
    }

    public var kind: Kind
    public var title: String
    public var advice: String
    /// The first few files concerned, and how many more there are.
    public var paths: [String] = []
    public var more: Int64 = 0

    public var id: Kind { kind }
}

/// The server's report on removing a bucket, with the choices it was asked with.
public struct BucketRemovalReport: Hashable, Sendable {
    public var answer: WsModel.VaultRemoteRemoval
    public var choices: BucketRemovalChoices
    public var isPaused: Bool

    public init(_ answer: WsModel.VaultRemoteRemoval, choices: BucketRemovalChoices, isPaused: Bool) {
        self.answer = answer
        self.choices = choices
        self.isPaused = isPaused
    }

    private var plan: WsModel.VaultRemoteRemoval.Plan { answer.plan }

    /// The server found nothing in the way. It checks again when the removal starts.
    public var isPossible: Bool { answer.blockers.isEmpty }

    /// "1,170 of the vault's 1,200 files (80 GB)".
    public var heldText: String { "\(plan.held.formatted()) of the vault's \(BucketText.files(plan.files, plan.bytes))" }

    /// Files whose only copy is the server's own once the bucket is gone; nil when there are none.
    public var thenOnlyOnServer: String? {
        plan.diskOnly.files > 0
            ? "\(BucketText.files(plan.diskOnly.files, plan.diskOnly.bytes)), until the other buckets have them" : nil
    }

    /// The offer to download what only this bucket has, and what that costs; nil when there is nothing to download.
    public var fetchOffer: String? {
        plan.onlyCopy.files > 0
            ? "Download the \(BucketText.files(plan.onlyCopy.files, plan.onlyCopy.bytes)) only this bucket has to the server first"
            : nil
    }

    /// What that download costs; nil: not known (``unpricedReason`` may say why).
    public var fetchCost: Decimal? { currency == nil ? nil : BucketEstimate.amount(plan.fetchCost) }
    public var currency: String? { plan.currency.flatMap { $0.isEmpty ? nil : $0 } }
    public var unpricedReason: String? { plan.unpriced.flatMap { $0.isEmpty ? nil : $0 } }

    /// The question whether archived copies are enough; nil when it doesn't come up.
    public var archivedOffer: String? {
        plan.onlyArchived.files > 0
            ? "I accept that \(BucketText.files(plan.onlyArchived.files, plan.onlyArchived.bytes)) can only be opened after a restore, which takes hours and is billed"
            : nil
    }

    /// What is in the way as the removal was asked for. The server's blockers decide; its plan says which of the cases
    /// behind one code it is. A blocker without words here keeps the server's sentence, so none is ever left out.
    public var problems: [BucketRemovalProblem] {
        typealias Code = WsModel.VaultRemoteRemoval.Blocker.Code
        var out: [BucketRemovalProblem] = []
        for (index, blocker) in answer.blockers.enumerated() {
            let known: [BucketRemovalProblem] = switch blocker.code {
            case Code.onlyCopy: onlyCopyProblems
            case Code.fetchNoSpace:
                [.init(kind: .noSpace, title: "The files don't fit on the server",
                       advice: "Free some space there or raise the vault's quota, or wait until another bucket has them.")]
            case Code.onlyArchivedCopies:
                [.init(kind: .archived,
                       title: "\(BucketText.files(plan.onlyArchived.files)) would be left only as archived copies",
                       advice: "Opening one would need a restore first. That takes hours and is billed. Accept that above, or restore them first with vh fs restore.",
                       paths: plan.onlyArchived.paths, more: rest(plan.onlyArchived.files, plan.onlyArchived.paths))]
            default: []
            }
            out += known.isEmpty ? [.init(kind: .other(index), title: blocker.message, advice: "")] : known
        }
        var seen: Set<BucketRemovalProblem.Kind> = []
        return out.filter { seen.insert($0.kind).inserted }
    }

    private var onlyCopyProblems: [BucketRemovalProblem] {
        var out: [BucketRemovalProblem] = []
        let only = plan.onlyCopy
        if only.files > 0, !choices.fetchFirst {
            out.append(.init(kind: .onlyCopy,
                             title: "\(BucketText.files(only.files)) \(only.files == 1 ? "is" : "are") only in this bucket",
                             advice: "Wait until another bucket has \(only.files == 1 ? "it" : "them") too, or download \(only.files == 1 ? "it" : "them") to the server first.",
                             paths: only.paths, more: rest(only.files, only.paths)))
        } else if plan.unreadable > 0 {
            let one = plan.unreadable == 1
            out.append(.init(kind: .unreadable,
                             title: "\(BucketText.files(plan.unreadable)) that \(one ? "is" : "are") only in this bucket can't be downloaded now",
                             advice: isPaused
                                ? "The bucket is paused. Resume it, then try again."
                                : "\(one ? "It is" : "They are") archived there, or access to the bucket is off. Restore archived files with vh fs restore, or turn access on again.",
                             paths: only.paths, more: rest(only.files, only.paths)))
        }
        if plan.trash.files > 0 {
            out.append(.init(kind: .trash,
                             title: "\(BucketText.files(plan.trash.files)) in the trash \(plan.trash.files == 1 ? "is" : "are") only in this bucket",
                             advice: "Restore \(plan.trash.files == 1 ? "it" : "them"), or wait until the next sync has emptied the trash.",
                             paths: plan.trash.paths, more: rest(plan.trash.files, plan.trash.paths)))
        }
        if plan.versions > 0 {
            out.append(.init(kind: .versions,
                             title: plan.versions == 1 ? "1 earlier version of a file is only in this bucket"
                                : "\(plan.versions.formatted()) earlier versions of files are only in this bucket",
                             advice: "Restore the ones you need from the file's history, or delete them."))
        }
        return out
    }

    private func rest(_ files: Int64, _ paths: [String]) -> Int64 { max(0, files - Int64(paths.count)) }
}

// MARK: - While it runs

/// What the server does with a vault's buckets in the background (`vault.remote.status`): taking one away, or moving
/// the whole vault to or from its only bucket.
public struct BucketOperation: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// One of several buckets is taken away, with what was chosen then.
        case removal(remoteID: Int64, choices: BucketRemovalChoices)
        /// The vault gives up its only bucket.
        case detach
        /// A local vault gets its first bucket.
        case attach
    }

    public var kind: Kind
    public var bucket: String
    /// The tier its files are sent to; nil: the provider's default, or nothing is sent.
    public var storageTier: String?
    /// It stopped, and can be resumed or given up.
    public var isStopped: Bool
    public var isAbortRequested: Bool
    /// Before the vault switched, so it can still be given up.
    public var canAbort: Bool
    /// The vault switched already; only a first sync is left.
    public var hasSwitched: Bool
    public var phase: String
    /// How far it is; nil while the server doesn't know.
    public var progress: WsModel.VaultRemoteProgress?
    public var error: String?
    /// The server stopped the move to a first bucket because it couldn't say what it costs, and why in its words.
    /// Resuming then takes the person's word that this is fine.
    public var unpriced: String?
    /// What a stopped move to a first bucket was started with; nil when it can't be resumed.
    public var attachDraft: NewBucketDraft?

    private static let detachRunning: Set<String> = ["preparing", "hydrating", "verifying", "cutover"]
    private static let attachRunning: Set<String> = ["preparing", "uploading", "catching_up", "verifying", "cutover"]

    /// Nil when nothing is unfinished. A detach or removal wins over an attach, as on the server.
    public init?(_ status: WsModel.VaultRemoteStatus?) {
        guard let status else { return nil }
        let state: String
        if let detach = status.detach, Self.detachRunning.contains(detach.state) || detach.state == "failed" {
            state = detach.state
            kind = detach.removal?.wrapped.map {
                .removal(remoteID: $0.remoteID, choices: .init(fetchFirst: $0.fetchFirst, archivedOk: $0.archivedOk))
            } ?? .detach
            bucket = detach.bucket
            isAbortRequested = detach.abortRequestedAt != nil
            error = detach.lastError
        } else if let attach = status.attach, Self.attachRunning.contains(attach.state) || attach.state == "failed" {
            state = attach.state
            kind = .attach
            bucket = attach.bucket
            storageTier = attach.storageTier
            isAbortRequested = attach.abortRequestedAt != nil
            error = attach.lastError
            if state == "failed", !isAbortRequested { attachDraft = NewBucketDraft(resuming: attach) }
        } else {
            return nil
        }
        isStopped = state == "failed"
        hasSwitched = state == "cutover"
        canAbort = !hasSwitched && !isAbortRequested
        progress = status.progress
        phase = Self.phaseText(status.progress?.phase ?? state)
        if error?.isEmpty == true { error = nil }
        if kind == .attach, isStopped, let match = error?.firstMatch(of: Self.unpricedError) {
            unpriced = String(match.1)
            error = nil
        }
    }

    /// The one stop the server gives no code for, only the flag of its own command.
    private static var unpricedError: Regex<(Substring, Substring)> {
        /cost can't be priced \((.*)\); start it again with --accept-unpriced/
    }

    /// Something still goes on in the background, so the status is worth asking for often.
    public var isWorking: Bool { !isStopped || isAbortRequested }

    public var isRemoval: Bool {
        if case .removal = kind { return true }
        return false
    }

    /// The share of the work done, by bytes, else by files; nil while it is unknown.
    public var share: Double? {
        guard let progress else { return nil }
        if progress.bytesTotal > 0 { return min(1, Double(progress.bytesDone) / Double(progress.bytesTotal)) }
        return progress.filesTotal > 0 ? min(1, Double(progress.filesDone) / Double(progress.filesTotal)) : nil
    }

    public var badge: String {
        let what = switch kind {
        case .removal: "Removing a bucket"
        case .detach: "Detaching"
        case .attach: "Adding a bucket"
        }
        return isStopped ? "\(what), stopped" : what
    }

    public var headline: String {
        guard isStopped else { return phase }
        if isAbortRequested { return "Ending" }
        return switch kind {
        case .removal: "Removing the bucket stopped"
        case .detach: "Stopped before the switch"
        case .attach: "Adding the bucket stopped"
        }
    }

    public var explanation: String {
        if isAbortRequested {
            return kind == .attach ? "The server is ending it, and deletes what it uploaded." : "The server is ending it."
        }
        switch (kind, isStopped) {
        case (.removal, true):
            return "The vault still uses the bucket and syncs with it as before. Resume to go on removing it, or keep it."
        case (.removal, false):
            return "The vault stays in use and sends nothing more to this bucket. First the server checks its copy of every file no other bucket has. The bucket itself is left as it is."
        case (.attach, true) where unpriced != nil:
            return "The vault is as it was before, on the server only."
        case (.attach, true):
            return attachDraft == nil
                ? "The vault is as it was before, on the server only. The credential this used was deleted, so it can only be ended. Then you can start again with another one."
                : "The vault is as it was before, on the server only. Resume to go on with what is uploaded already, or end it."
        case (.detach, true):
            return "The vault is as it was before. Resume it or end it in the web console, or with vh vault remote."
        case (.detach, false):
            return "The vault stays in use and keeps syncing until every file is held and checked on the server. Then it switches in one step. Follow or end it in the web console, or with vh vault remote."
        case (.attach, false):
            return hasSwitched
                ? "The vault uses the bucket now. The server finishes with a first sync."
                : "The vault stays in use until every upload is checked. Then it starts to use the bucket in one step. The server goes on when you close this window or quit Vaulthalla."
        }
    }

    private static func phaseText(_ phase: String) -> String {
        switch phase {
        case "preparing": "Checking the vault and the bucket"
        case "uploading": "Uploading the files"
        case "catching_up": "Sending what changed meanwhile"
        case "hydrating": "Fetching and checking the files on the server"
        case "verifying": "Checking"
        case "cutover": "Switching over"
        case "failed": "Stopped"
        default: phase
        }
    }

    /// A stopped removal can be taken up again, starting from what was chosen then.
    public var resumable: (remoteID: Int64, choices: BucketRemovalChoices)? {
        guard isStopped, !isAbortRequested, case .removal(let remoteID, let choices) = kind else { return nil }
        return (remoteID, choices)
    }
}

/// How the last removal ended, when nothing is unfinished.
public struct BucketRemovalOutcome: Hashable, Sendable {
    public var bucket: String
    /// False: the person kept the bucket.
    public var removed: Bool
    public var at: Int64?

    public init?(_ status: WsModel.VaultRemoteStatus?) {
        guard let detach = status?.detach, detach.removal?.wrapped != nil else { return nil }
        switch detach.state {
        case "done": (removed, at) = (true, detach.doneAt)
        case "aborted": (removed, at) = (false, detach.abortedAt)
        default: return nil
        }
        bucket = detach.bucket
    }
}
