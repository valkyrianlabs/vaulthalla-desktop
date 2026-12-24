public import Foundation
public import VHContract

// Giving a vault that is only on the server its first bucket (`vault.remote.attach`; the server's
// design/storage/attach-remote.md). The server checks everything (the vault, its keys, that the bucket is empty and can
// be written) before it asks for the person's approval, and starts nothing it would refuse. There is no estimate to ask
// for first, unlike with another bucket (BucketAdding.swift): the server works the cost out once it has started, and
// stops before the first upload if it has no price and the person didn't accept that.

extension NodeQueries {
    /// Whether the node can move a local vault to a bucket, say how that goes, stop it, and show the bucket afterwards.
    /// Any other node (and one that hasn't said what it has) isn't offered it.
    public var attachesBuckets: Bool {
        showsBuckets && [WsCommand.vaultRemoteAttach, .vaultRemoteStatus, .vaultRemoteAbort]
            .allSatisfy { supports(command: $0) == .yes }
    }
}

extension NewBucketDraft {
    /// What starts the move, or takes a stopped one up again. A vault's first bucket gets its short name from the server.
    /// `pricing` only where the question was asked. Nil while the form isn't complete.
    public func attachPayload(vaultID: Int64, acceptUnpriced: Bool, pricing: PricingChoice? = nil)
        -> Ws.Vault.Remote.Attach.Payload?
    {
        guard let apiKeyID, !trimmedBucket.isEmpty else { return nil }
        let tier = storageTier.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(vaultID: vaultID, apiKeyID: apiKeyID, bucket: trimmedBucket,
                     storageTier: tier.isEmpty ? nil : .value(tier), acceptUnpriced: acceptUnpriced,
                     pricingSource: pricing.map { .value($0.attachAnswer) })
    }

    /// What a stopped move was started with; nil when its credential was deleted meanwhile, so it can only be ended.
    public init?(resuming attach: WsModel.VaultRemoteAttach) {
        guard let key = attach.apiKeyID else { return nil }
        self.init()
        apiKeyID = key
        bucket = attach.bucket
        storageTier = attach.storageTier ?? ""
    }
}

extension PricingChoice {
    /// The `vault.remote.attach` answer.
    public var attachAnswer: Ws.Vault.Remote.Attach.Payload.PricingSource {
        switch self {
        case .sovereign: .sovereign
        case .cloudFallback: .cloudFallback
        }
    }
}

// MARK: - What it costs

/// Whether the server will be able to say what the upload costs, as far as this Mac can tell before the start. Never an
/// amount: the server gives none before it starts.
public enum AttachCost: Hashable, Sendable {
    /// It works the cost out after the start.
    case workedOut
    /// It may well have no price for this tier.
    case doubtful(tier: String)
    /// It has no prices at all, and why.
    case unknown(reason: String)

    /// The AWS tiers the server's price catalog covers. Only a hint: a newer server may know more.
    private static let pricedAwsTiers: Set<String> = ["", "standard", "standard_ia"]

    /// - Parameters:
    ///   - source: the node's pricing source; nil: not known, or an older server.
    ///   - catalog: its price catalog; nil: not known, or not this account's to see.
    public init(tier: String, provider: String?, source: PricingSourceFacts?, catalog: PricingCatalogFacts?) {
        if source?.disabled == true || catalog?.disabled == true {
            self = .unknown(reason: "Prices are turned off on this server.")
        } else if source?.decided == false {
            self = .unknown(reason: "This server has no source for prices yet.")
        } else if case .unavailable? = catalog?.state {
            self = .unknown(reason: "This server has no prices right now.")
        } else if provider == WsModel.APIKey.Provider.aws, !Self.pricedAwsTiers.contains(tier) {
            self = .doubtful(tier: BucketTier.title(tier, provider: provider))
        } else {
            self = .workedOut
        }
    }

    /// Without accepting an unknown cost, the server would stop right after the approval.
    public var needsAcceptance: Bool {
        if case .unknown = self { return true }
        return false
    }

    public var text: String {
        switch self {
        case .workedOut:
            "The server works out the cost once it starts. If it can't, it stops before it uploads anything, unless you accept that here."
        case .doubtful(let tier):
            "The server may have no price for \(tier). Then it stops before it uploads anything, unless you accept that here."
        case .unknown(let reason):
            "\(reason) So it can't say what the upload costs, and starts only if you accept that."
        }
    }

    public static let acceptance = "Start even if the server can't say what it costs"

    /// AWS's own price list, for what the server can't say.
    public static let awsPrices = URL(string: "https://aws.amazon.com/s3/pricing/")!
}

// MARK: - Before starting

/// What the person reads before a vault moves to its first bucket.
public struct AttachReview: Hashable, Sendable {
    /// Something to know first.
    public enum Warning: Hashable, Sendable {
        case archive(BucketTier)
        case minimumTime(BucketTier)
        case backblazeLifecycle

        public var title: String? {
            switch self {
            case .archive(let tier): "\(tier.title) is an archive"
            case .minimumTime: nil
            case .backblazeLifecycle: BucketEstimate.Warning.backblazeLifecycle.title
            }
        }

        /// One paragraph each.
        public var paragraphs: [String] {
            switch self {
            case .archive(let tier):
                [
                    "While a file is on the server's disk, it opens at once. A file whose only copy is in the bucket can't be opened until it is restored, with vh fs restore on the server. That takes \(tier.restoreWait ?? "hours"), and AWS bills it.",
                    "Every file stays on the server at first. A limit never takes one away whose other copy is archived. Only you can, by freeing its space in Files and accepting the wait.",
                ] + (tier.minimumDays.map { [Self.minimum($0)] } ?? [])
            case .minimumTime(let tier): tier.minimumDays.map { [Self.minimum($0)] } ?? []
            case .backblazeLifecycle: [BucketEstimate.Warning.backblazeLifecycle.text]
            }
        }

        private static func minimum(_ days: Int) -> String {
            "AWS bills every file for at least \(days) days, also when you delete or change it sooner, or stop the upload."
        }
    }

    public var warnings: [Warning]

    public init(tier: String, provider: String?) {
        warnings = []
        if let known = BucketTier.known(tier, provider: provider) {
            if known.restoreWait != nil {
                warnings.append(.archive(known))
            } else if known.minimumDays != nil {
                warnings.append(.minimumTime(known))
            }
        }
        if provider == WsModel.APIKey.Provider.backblazeB2 { warnings.append(.backblazeLifecycle) }
    }

    /// What happens to the vault, in the order it happens.
    public static let steps = "The vault stays in use while the server uploads its files, encrypted, and checks each one. Then it starts to use the bucket in one step. Until then you can stop it, and the vault stays as it is now."

    /// Where the files are afterwards; an archive's warning says it already.
    public var afterwards: String? {
        for case .archive in warnings { return nil }
        return "Afterwards every file is still on the server's disk too. You choose later what may leave it."
    }
}

extension BucketRefusal {
    /// Why this vault can't move to a bucket now, from what its key status says; nil: ask the server, which decides.
    /// `keys` is nil when it isn't known, or not this account's to see.
    public static func knownBeforeAttaching(_ keys: WsModel.VaultKeyStatus?, vaultID: Int64) -> BucketRefusal? {
        guard let keys else { return nil }
        if keys.rotationInProgress { return BucketRefusal(code: "key_rotation_running", vaultID: vaultID) }
        if !keys.missingVersions.isEmpty { return BucketRefusal(code: "key_version_missing", vaultID: vaultID) }
        // A local vault doesn't need recovery material, so its state says "not required" where a bucket would need it.
        typealias State = WsModel.VaultRecoveryMaterial.State
        if let recovery = keys.recovery, !recovery.exportCurrent,
           recovery.state == State.notRequired || recovery.state == State.recoveryMaterialMissing {
            return BucketRefusal(code: "recovery_material_missing", vaultID: vaultID)
        }
        return nil
    }
}

/// Ending a move to a first bucket before the vault switched.
public enum AttachStopText {
    public static let sheet = "The vault stays as it is now, on the server only. The server deletes what it uploaded."

    /// What the provider still bills after that; nil when the tier has no shortest time, or nothing was uploaded.
    public static func billing(_ operation: BucketOperation) -> String? {
        guard operation.unpriced == nil else { return nil }
        // Only AWS's tiers are known to have one, and no other provider has tiers of these names.
        return BucketTier.known(operation.storageTier, provider: WsModel.APIKey.Provider.aws)?.minimumDays.map {
            "AWS bills what was uploaded for at least \($0) days all the same."
        }
    }
}

// MARK: - How it ended

/// How a vault's move to its first bucket ended, when nothing is unfinished and it is still worth saying.
public enum BucketAttachOutcome: Hashable, Sendable {
    /// The vault uses the bucket now.
    case moved(bucket: String, at: Int64?)
    /// The person stopped it. What was uploaded was deleted.
    case stopped(bucket: String, at: Int64?)

    /// How long the vault's settings go on explaining a move that is done.
    private static let explained: Int64 = 7 * 86_400

    public init?(_ status: WsModel.VaultRemoteStatus?, now: Date = .now) {
        guard let status, BucketOperation(status) == nil, let attach = status.attach else { return nil }
        // A vault that left its bucket again has a newer story.
        let left = status.detach?.doneAt ?? 0
        let isS3 = status.type == WsModel.Vault.TypeValue.s3
        switch attach.state {
        case WsModel.VaultRemoteAttach.State.done where isS3:
            guard let at = attach.doneAt, at > left, Int64(now.timeIntervalSince1970) - at < Self.explained
            else { return nil }
            self = .moved(bucket: attach.bucket, at: at)
        case WsModel.VaultRemoteAttach.State.aborted where !isS3:
            guard (attach.abortedAt ?? .max) > left else { return nil }
            self = .stopped(bucket: attach.bucket, at: attach.abortedAt)
        default: return nil
        }
    }
}

/// What a vault that just got its first bucket is like, by the strategy the server gave it.
public enum AttachedVaultText {
    public static let title = "This vault has its first bucket"

    public static func text(strategy: String?, isArchive: Bool) -> String {
        let first = "Every file is still on the server's disk, and the bucket has an encrypted copy."
        return switch strategy {
        case "cache" where isArchive:
            first + " A file leaves the server only when you free its space in Files. Opening it then needs a restore, which takes hours. Choose Keep on Server in Files for what must never leave."
        case "cache":
            first + " A file leaves the server only when you free its space in Files or set a limit. Choose Keep on Server in Files for what must never leave."
        case nil: first
        default:
            first + " With the vault's sync strategy they stay there. Choose Cache under Sync if you want to free space on the server."
        }
    }
}
