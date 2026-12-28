public import Foundation
public import VHContract

// Giving a vault one more bucket (`vault.remote.add`), in two steps: the form, then what filling the bucket sends and
// costs. Without `start` the server lists the bucket and writes nothing; only ``BucketCommands/add(_:signer:context:)``
// sends `start`, with a person's approval.

/// What the Add form holds.
public struct NewBucketDraft: Hashable, Sendable {
    public typealias Payload = Ws.Vault.Remote.Add.Payload

    public var apiKeyID: Int64?
    public var bucket = ""
    /// Its short name; empty: the server names it after its provider.
    public var name = ""
    /// "" = the provider's default.
    public var storageTier = ""

    public init() {}

    public var trimmedBucket: String { bucket.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The server's rule for a short name (requireRemoteName): commands also name a bucket by its number, so digits
    /// alone aren't a name.
    public func nameProblem(taken: [String]) -> String? {
        let name = trimmedName
        guard !name.isEmpty else { return nil }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_-")
        guard name.count <= 32, name.allSatisfy(allowed.contains), let first = name.first, first != "_", first != "-",
              !name.allSatisfy({ ("0"..."9").contains($0) })
        else {
            return "Use up to 32 lowercase letters, digits, - or _. Start with a letter or digit, and don't use only digits."
        }
        return taken.contains(name) ? "This vault has a bucket with that name." : nil
    }

    /// What asks the server for the estimate: the bucket is listed and nothing is written. Nil while the form isn't
    /// complete.
    public func estimatePayload(vaultID: Int64, taken: [String]) -> Payload? {
        guard let apiKeyID, !trimmedBucket.isEmpty, nameProblem(taken: taken) == nil else { return nil }
        let tier = storageTier.trimmingCharacters(in: .whitespacesAndNewlines)
        return Payload(vaultID: vaultID, apiKeyID: apiKeyID, bucket: trimmedBucket,
                       name: trimmedName.isEmpty ? nil : .value(trimmedName),
                       storageTier: tier.isEmpty ? nil : .value(tier), start: false)
    }
}

// MARK: - What it costs

/// The server's estimate for adding a bucket, as rows, one total and what a person should know before saying yes.
public struct BucketEstimate: Hashable, Sendable {
    /// Something to know before starting.
    public enum Warning: Hashable, Sendable {
        case downloadsBilled
        case waitingForRestore(files: Int64, bytes: Int64)
        case sourceUnavailable(files: Int64)
        case nothingToCopy(files: Int64)
        case archiveTier(hint: String)
        case backblazeLifecycle
        case syncOff

        public var title: String? {
            switch self {
            case .archiveTier: "This tier is an archive"
            case .backblazeLifecycle: "Set one rule at Backblaze"
            default: nil
            }
        }

        public var text: String {
            switch self {
            case .downloadsBilled:
                "Some files aren't on the server any more. They are downloaded from a bucket the vault already has, which its provider bills."
            case .waitingForRestore(let files, let bytes):
                "\(BucketText.files(files, bytes)) can't be copied yet, because \(files == 1 ? "it is" : "they are") archived. Restore \(files == 1 ? "it" : "them") on the server with vh fs restore. The bucket keeps filling until then."
            case .sourceUnavailable(let files):
                "\(BucketText.files(files)) can't be read from the vault's other buckets right now. \(files == 1 ? "It is" : "They are") copied once that works again."
            case .nothingToCopy(let files):
                "\(BucketText.files(files)) \(files == 1 ? "is" : "are") neither on the server nor in a bucket, so there is nothing to copy."
            case .archiveTier(let hint): hint
            case .backblazeLifecycle:
                "Backblaze only hides deleted files and keeps billing them. In the Backblaze console, open the bucket's lifecycle settings and add a rule: prefix o/, delete 1 day after hiding. Never use a rule for the whole bucket or for .vaulthalla/."
            case .syncOff:
                "This vault's sync is off. Nothing is sent to the bucket until you turn it on under Sync."
            }
        }

        public var isSerious: Bool {
            if case .nothingToCopy = self { return true }
            return false
        }
    }

    public struct Source: Hashable, Sendable {
        public var bucket: String
        public var files: Int64
        public var bytes: Int64
        public var cost: Decimal?
    }

    public var bucket: String
    public var provider: String
    public var storageTier: String?
    public var uploadFiles: Int64
    public var uploadBytes: Int64
    public var uploadCost: Decimal?
    /// What is downloaded from the vault's other buckets first.
    public var downloads: [Source]
    /// Read back from the new bucket to check it.
    public var checkFiles: Int64
    public var checkBytes: Int64
    /// Everything once, at list prices; nil when a part of it has no price. Never a guess.
    public var total: Decimal?
    /// Nil when nothing could be priced.
    public var currency: String?
    /// Why there is no price, in the server's words.
    public var unpricedReason: String?
    public var warnings: [Warning]

    public init(_ answer: WsModel.VaultRemoteAdd) {
        let e = answer.estimate
        bucket = answer.bucket
        provider = answer.provider
        storageTier = answer.storageTier
        uploadFiles = e.upload.files
        uploadBytes = e.upload.bytes
        uploadCost = Self.amount(e.upload.estimatedCost)
        downloads = e.fetched.map {
            Source(bucket: $0.bucket, files: $0.files, bytes: $0.bytes, cost: Self.amount($0.estimatedCost))
        }
        checkFiles = e.checkFiles
        checkBytes = e.checkBytes
        currency = e.currency.flatMap { $0.isEmpty ? nil : $0 }
        unpricedReason = e.unpriced.flatMap { $0.isEmpty ? nil : $0 }
        total = currency == nil || unpricedReason != nil ? nil
            : ([uploadCost] + downloads.map(\.cost)).reduce(Decimal?.some(0)) { sum, part in
                guard let sum, let part else { return nil }
                return sum + part
            }

        warnings = []
        if !e.fetched.isEmpty { warnings.append(.downloadsBilled) }
        if e.waitingForRestore > 0 {
            warnings.append(.waitingForRestore(files: e.waitingForRestore, bytes: e.waitingBytes))
        }
        if e.sourceUnavailable > 0 { warnings.append(.sourceUnavailable(files: e.sourceUnavailable)) }
        if e.missing > 0 { warnings.append(.nothingToCopy(files: e.missing)) }
        if BucketTier.isArchive(answer.storageTier),
           let hint = BucketTier.hint(answer.storageTier, provider: answer.provider) {
            warnings.append(.archiveTier(hint: hint))
        }
        // Backblaze keeps deleted files, hidden and billed, until a lifecycle rule removes them. The server sets none.
        if answer.provider == WsModel.APIKey.Provider.backblazeB2 { warnings.append(.backblazeLifecycle) }
        if !answer.syncEnabled { warnings.append(.syncOff) }
    }

    /// The server's decimal string; nil when it gave none or it isn't a number.
    static func amount(_ text: String?) -> Decimal? {
        guard let text, text.wholeMatch(of: /\d+(\.\d+)?/) != nil else { return nil }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }
}

// MARK: - What can be told before asking

extension BucketRefusal {
    /// Why this vault can't get another bucket, from what its own row says; nil: ask the server, which decides.
    /// `oneRule`: the server has the one rule for a vault and its bucket, so a mirror may have any conflict setting.
    public static func knownBeforeAdding(_ vault: WsModel.Vault, buckets: Int, oneRule: Bool = false) -> BucketRefusal? {
        if vault.storageLayout == "transparent" { return .notEncrypted }
        if let layout = vault.storageLayout, !layout.isEmpty, layout != "opaque_v1" {
            return BucketRefusal(code: "layout_not_opaque", vaultID: vault.id)
        }
        if buckets >= BucketText.maxBuckets { return BucketRefusal(code: "too_many_remotes", vaultID: vault.id) }
        if !oneRule, let sync = vault.sync, MirrorPolicyRule.isRefused(strategy: sync.strategy, conflict: sync.conflictPolicy) {
            return BucketRefusal(code: "mirror_not_local", vaultID: vault.id)
        }
        return nil
    }
}

/// A vault that mirrors to several buckets must keep the local copy on a conflict: a server before 1.44 refuses
/// anything else.
public enum MirrorPolicyRule {
    public static let text = "A vault that mirrors to several buckets must keep the local copy when a file conflicts. Set On conflict to Keep local."

    public static func isRefused(strategy: String, conflict: String) -> Bool {
        strategy == "mirror" && conflict != "keep_local"
    }
}
