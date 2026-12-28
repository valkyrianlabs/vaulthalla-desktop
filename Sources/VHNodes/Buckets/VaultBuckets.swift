import Foundation
public import VHContract
import VHCore

// The buckets of one vault on a server (the server's design/storage/several-buckets.md; the web console's bucketRules.ts
// is the reference): what `vault.remote.list` answers, in words and figures. Pure: every number and every decision is
// the server's, and a value it doesn't know stays unknown. A server without `vault.remote.list` keeps the one-bucket
// screens, which read `Vault.bucket` alone.

/// One of a vault's buckets, as the server describes it.
public typealias VaultBucket = WsModel.VaultRemoteInfo

/// Counts and sizes the bucket texts share.
public enum BucketText {
    public static func files(_ count: Int64) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }

    /// "188 files (16 GB)".
    public static func files(_ count: Int64, _ bytes: Int64) -> String { "\(files(count)) (\(size(bytes)))" }

    public static func size(_ bytes: Int64) -> String { ByteSize.text(bytes) }

    /// How many buckets a vault may have (the server's kMaxRemotes; it decides).
    public static let maxBuckets = 4
}

extension NodeQueries {
    /// Whether the node shows and changes a vault's buckets one by one. Any other node (and one that hasn't said what
    /// it has) keeps the one-bucket settings.
    public var showsBuckets: Bool { supports(command: .vaultRemoteList) == .yes }
}

// MARK: - State

public enum BucketState: Hashable, Sendable {
    /// It doesn't hold every file yet; the vault's sync is filling it.
    case filling
    case active
    case paused
    case removing
    /// A state this version doesn't know, as the server wrote it.
    case other(String)

    public init(_ raw: String) {
        self = switch raw {
        case VaultBucket.State.filling: .filling
        case VaultBucket.State.active: .active
        case VaultBucket.State.paused: .paused
        case VaultBucket.State.removing: .removing
        default: .other(raw)
        }
    }

    public var label: String {
        switch self {
        case .filling: "Filling"
        case .active: "Active"
        case .paused: "Paused"
        case .removing: "Being removed"
        case .other(let raw): raw.isEmpty ? "Unknown" : raw
        }
    }

    /// Something is going on in the background, so the list is worth asking for often.
    public var isMoving: Bool { self == .filling || self == .removing }
}

extension WsModel.VaultRemoteInfo {
    public var bucketState: BucketState { BucketState(state) }

    /// The console's name for its provider; nil when the server doesn't say.
    public var providerName: String? { provider.flatMap { $0.isEmpty ? nil : $0 } }
}

// MARK: - What it holds

extension WsModel.VaultRemoteInfo.Fill {
    /// Files the bucket doesn't hold yet, whatever they wait for.
    public var lacking: Int64 { pendingFiles + waitingForRestore + sourceUnavailable + missing }

    public var held: Int64 { max(0, files - lacking) }

    /// The share of the vault the bucket holds: by bytes where every missing file has a known size, else by files.
    /// Never 1 while a file is missing.
    public var share: Double {
        guard files > 0 else { return 1 }
        let byFiles = Double(held) / Double(files)
        guard bytes > 0, sourceUnavailable + missing == 0 else { return byFiles }
        let byBytes = min(1, max(0, Double(bytes - pendingBytes - waitingBytes) / Double(bytes)))
        return byBytes >= 1 && lacking > 0 ? byFiles : byBytes
    }

    /// "44%"; "100%" only when nothing is missing.
    public var percentText: String { "\(lacking <= 0 ? 100 : min(99, Int(share * 100)))%" }

    /// "All 1,200" or "488 of 1,200".
    public var filesText: String {
        lacking > 0 ? "\(held.formatted()) of \(files.formatted())" : "All \(files.formatted())"
    }
}

/// How far a bucket is, in one line with a share, and what the files it lacks wait for. Nil when there is nothing to
/// say: the server doesn't know, or the bucket holds everything and is in use.
public struct BucketFilling: Hashable, Sendable {
    public var headline: String
    public var share: Double
    public var percent: String
    /// Files only a person can help with. `isSerious`: there is nothing to copy them from.
    public struct Note: Hashable, Sendable {
        public var text: String
        public var isSerious = false
    }

    public var notes: [Note]

    public init?(_ bucket: VaultBucket, syncEnabled: Bool?) {
        guard let fill = bucket.fill?.wrapped else { return nil }
        let state = bucket.bucketState
        guard state != .removing, fill.lacking > 0 || state == .filling else { return nil }
        share = fill.share
        percent = fill.percentText
        if fill.lacking <= 0 {
            headline = "Every file is there. The next sync checks them."
        } else if fill.pendingFiles > 0 {
            headline = BucketText.files(fill.pendingFiles, fill.pendingBytes)
                + (state == .paused ? (fill.pendingFiles == 1 ? " waits" : " wait") + " until you resume" : " left to send")
        } else {
            headline = "Waiting for the files below"
        }
        notes = []
        if fill.waitingForRestore > 0 {
            let one = fill.waitingForRestore == 1
            notes.append(Note(text: "\(BucketText.files(fill.waitingForRestore, fill.waitingBytes)) \(one ? "is" : "are") archived in the other buckets. Restore \(one ? "it" : "them") on the server with vh fs restore, then \(one ? "it is" : "they are") copied."))
        }
        if fill.sourceUnavailable > 0 {
            notes.append(Note(text: "\(BucketText.files(fill.sourceUnavailable)) can't be read from another bucket right now."))
        }
        if fill.missing > 0 {
            notes.append(Note(text: "\(BucketText.files(fill.missing)) \(fill.missing == 1 ? "is" : "are") neither on the server nor in a bucket.",
                              isSerious: true))
        }
        if syncEnabled == false, state != .paused {
            notes.append(Note(text: "The vault's sync is off, so nothing is sent on its own. Turn it on under Sync."))
        }
    }
}

// MARK: - Last sync

public enum BucketSync: Hashable, Sendable {
    /// The server knows of no sync with this bucket.
    case never
    case running(since: Int64)
    case succeeded(at: Int64)
    case stopped(at: Int64)
    case failed(at: Int64)
}

extension WsModel.VaultRemoteInfo {
    public var lastSync: BucketSync {
        guard let pass = lastPass?.wrapped else { return .never }
        let at = pass.finishedAt ?? pass.startedAt
        return switch pass.status {
        case "running", "pending": .running(since: pass.startedAt)
        case "success": .succeeded(at: at)
        case "cancelled": .stopped(at: at)
        default: .failed(at: at)
        }
    }

    /// Why the bucket is behind, when its last sync says so. A paused bucket says it elsewhere.
    public var syncProblem: String? {
        guard bucketState != .paused else { return nil }
        if let error = lastError?.wrapped, !error.isEmpty { return error }
        guard case .failed = lastSync else { return nil }
        return lastPass?.wrapped?.error.flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Access

extension WsModel.VaultRemoteAccess {
    public var label: String {
        switch mode {
        case Mode.full: "Full"
        case Mode.readOnly: "Read-only"
        case Mode.none: "None"
        default: mode.isEmpty ? "Unknown" : mode
        }
    }

    /// Who limited it: "user:ada" is ada, anything else the server itself.
    public var setByName: String? {
        guard let setBy, !setBy.isEmpty else { return nil }
        return setBy.hasPrefix("user:") ? String(setBy.dropFirst(5)) : "the server"
    }
}

/// A bucket whose access is limited: what that means, why, and the command that ends it (the server's own terminal is
/// the only place that changes access).
public struct BucketAccessLimit: Hashable, Sendable {
    public var title: String
    public var text: String
    public var reason: String?
    public var setBy: String?
    public var setAt: Int64?
    public var command: String

    public init?(_ bucket: VaultBucket, vaultID: Int64, several: Bool) {
        guard let access = bucket.access else { return nil }
        switch access.mode {
        case WsModel.VaultRemoteAccess.Mode.readOnly:
            title = "Access is read-only"
            text = "Files are read from this bucket as before. Nothing is uploaded or deleted there until access is full again."
        case WsModel.VaultRemoteAccess.Mode.none:
            title = "Access is off"
            text = several
                ? "Nothing is read from this bucket or sent to it. Files are read from the server or the vault's other buckets."
                : "Nothing is read from this bucket or sent to it. Files that aren't on the server can't be opened."
        default:
            return nil
        }
        reason = access.reason.flatMap { $0.isEmpty ? nil : $0 }
        setBy = access.setByName
        setAt = access.setAt
        command = "vh vault remote access \(vaultID) --set full" + (several ? " --remote \(bucket.name)" : "")
    }
}

// MARK: - Read order

/// When files that aren't on the server are read from a bucket.
public enum BucketReadOrder: Hashable, Sendable {
    /// Where the provider charges least for a download.
    case byPrice
    case rank(Int64)

    public static let first = Self.rank(0)
    public static let last = Self.rank(1000)

    public init(_ rank: Int64?) { self = rank.map(Self.rank) ?? .byPrice }

    public var label: String {
        switch self {
        case .byPrice: "By price"
        case .first: "First"
        case .last: "Last"
        case .rank(let rank): "Position \(rank)"
        }
    }

    /// The choices offered, with the saved one when it is another position.
    public static func choices(current: Self) -> [Self] {
        let usual = [byPrice, first, last]
        return usual.contains(current) ? usual : usual + [current]
    }
}

// MARK: - Changing one

/// What the bucket's Settings sheet holds: the tier of new files and the read order. The patch carries only what
/// differs from the saved bucket.
public struct BucketSettingsDraft: Hashable, Sendable {
    /// "" = the provider's default.
    public var storageTier: String
    public var readOrder: BucketReadOrder

    public init(_ bucket: VaultBucket) {
        storageTier = bucket.storageTier ?? ""
        readOrder = BucketReadOrder(bucket.readRank)
    }

    public func payload(saved: VaultBucket, vaultID: Int64) -> Ws.Vault.Remote.Set.Payload? {
        guard self != Self(saved) else { return nil }
        var payload = Ws.Vault.Remote.Set.Payload(vaultID: vaultID, remoteID: .value(saved.id))
        if storageTier != saved.storageTier ?? "" {
            // The server reads "default" as no tier; leaving it out would keep the old one.
            payload.storageTier = .value(storageTier.isEmpty ? "default" : storageTier)
        }
        if readOrder != BucketReadOrder(saved.readRank) {
            payload.readRank = switch readOrder {
            case .byPrice: .null
            case .rank(let rank): .value(rank)
            }
        }
        return payload
    }
}

extension WsModel.VaultRemoteInfo {
    public func pausePayload(_ paused: Bool, vaultID: Int64) -> Ws.Vault.Remote.Set.Payload {
        .init(vaultID: vaultID, remoteID: .value(id), paused: .value(paused))
    }

    /// What pausing means, for the question asked first.
    public static func pauseWarning(several: Bool) -> String {
        "Nothing is sent to it or read from it until you resume. Uploads and deletes wait\(several ? ", and files are read from the server or the vault's other buckets" : ""). \(several ? "" : "Files that aren't on the server can't be opened. ")Health shows the server as degraded meanwhile."
    }
}

// MARK: - Naming a vault's buckets

extension WsModel.Vault {
    /// Every bucket of the vault with its state where the server says it: `remotes`, or the one `bucket` of an older
    /// server (its state isn't known).
    private var namedBuckets: [(name: String, state: BucketState?)] {
        if let remotes, !remotes.isEmpty { return remotes.map { ($0.bucket, $0.bucketState) } }
        return bucket.map { [($0, nil)] } ?? []
    }

    public var bucketNames: [String] { namedBuckets.map(\.name) }

    public var hasSeveralBuckets: Bool { (remotes?.count ?? 0) > 1 }

    /// "photos-aws, photos-b2 (filling)": every bucket, with the state of one that isn't simply in use.
    public var bucketsText: String? {
        let named = namedBuckets
        guard !named.isEmpty else { return nil }
        return named.map { name, state in
            guard hasSeveralBuckets, let state, state != .active else { return name }
            return "\(name) (\(state.label.lowercased()))"
        }.joined(separator: ", ")
    }

    /// The credentials its buckets use.
    public var bucketCredentialIDs: Set<Int64> {
        if let remotes, !remotes.isEmpty { return Set(remotes.map(\.apiKeyID)) }
        return apiKeyID.map { [$0] } ?? []
    }
}

extension WsModel.VaultRemovalPlan {
    /// The plan names several buckets in one text ("a, b"); a bucket's name has no comma.
    public var bucketNames: [String] {
        (bucket ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

// MARK: - Storage tiers

/// The storage tiers one of several buckets can have for new files, per provider, with what choosing one means (the
/// console's list, which the server's follows). The one-bucket forms keep their own, shorter list
/// (``VaultStorageDraft/tiers(provider:)``): older servers take no more.
public struct BucketTier: Identifiable, Hashable, Sendable {
    /// "" = the provider's default.
    public var id: String
    public var title: String
    public var hint: String?
    /// The provider bills a file for at least so long, also when it is deleted or replaced sooner.
    public var minimumDays: Int?
    /// How long a restore takes before a file that is only there can be read. Nil: it is read at once.
    public var restoreWait: String?

    private static let fee = "Reads are immediate, with a retrieval fee for every GB."

    private static func cold(_ id: String, _ title: String, _ days: Int, _ more: String = "") -> BucketTier {
        BucketTier(id: id, title: title, hint: "\(fee) Minimum storage duration \(days) days.\(more)", minimumDays: days)
    }

    private static func archive(_ id: String, _ title: String, _ wait: String, _ days: Int) -> BucketTier {
        BucketTier(id: id, title: title,
                   hint: "Files stored only in the bucket can't be read until you request a restore (vh fs restore), which takes \(wait) and is billed by AWS. Minimum storage duration \(days) days. For large files you rarely read.",
                   minimumDays: days, restoreWait: wait)
    }

    /// Nil: the provider has no tiers to choose from.
    public static func choices(provider: String?) -> [BucketTier]? {
        switch provider {
        // Its name on a credential, and in an estimate.
        case WsModel.APIKey.Provider.aws, "AWS S3":
            [BucketTier(id: "", title: "Provider default"),
             BucketTier(id: "standard", title: "Standard"),
             cold("standard_ia", "Standard-IA", 30),
             cold("onezone_ia", "One Zone-IA", 30, " Kept in one Availability Zone: not for the only copy of a file."),
             BucketTier(id: "intelligent_tiering", title: "Intelligent-Tiering",
                        hint: "AWS bills a monthly monitoring fee for every file of \(ByteSize.text(128 << 10)) or more."),
             cold("glacier_ir", "Glacier Instant Retrieval", 90),
             archive("glacier", "Glacier Flexible Retrieval", "3 to 12 hours", 90),
             archive("deep_archive", "Glacier Deep Archive", "12 to 48 hours", 180)]
        case WsModel.APIKey.Provider.cloudflareR2:
            [BucketTier(id: "", title: "Provider default"),
             BucketTier(id: "standard", title: "Standard"),
             BucketTier(id: "infrequent_access", title: "Infrequent Access")]
        default: nil
        }
    }

    /// The tier as this version knows it; nil for one it doesn't know.
    public static func known(_ tier: String?, provider: String?) -> BucketTier? {
        choices(provider: provider)?.first { $0.id == tier ?? "" }
    }

    public static func title(_ tier: String?, provider: String?) -> String {
        guard let tier, !tier.isEmpty else { return "Provider default" }
        return known(tier, provider: provider)?.title ?? tier
    }

    public static func hint(_ tier: String?, provider: String?) -> String? { known(tier, provider: provider)?.hint }

    /// A file there has to be restored before it can be opened.
    public static func isArchive(_ tier: String?) -> Bool { tier == "glacier" || tier == "deep_archive" }
}
