public import Foundation
public import VHContract

// Vault Settings (#131): what the sheet's forms hold while a person edits them, and the patches they become. The web
// console's VaultSettings, VaultSync and RecoveryPanel are the reference for which settings exist and how they read;
// the daemon validates and authorizes every change. Every patch carries only what differs from the saved values, so
// an untouched setting is never sent (and never trips a check the person didn't ask for).

/// Whether a setting can be changed here, and why not.
public enum SettingAvailability: Hashable, Sendable {
    case available
    case unavailable(String)

    public var isAvailable: Bool { self == .available }

    public var reason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// A size unit for quotas.
public enum ByteUnit: String, CaseIterable, Identifiable, Hashable, Sendable {
    case mib = "MiB", gib = "GiB", tib = "TiB"

    public var id: Self { self }

    public var bytes: Int64 {
        switch self {
        case .mib: 1 << 20
        case .gib: 1 << 30
        case .tib: 1 << 40
        }
    }
}

/// Text helpers shared by the forms.
public enum SettingsText {
    /// A size as an amount in the largest unit that holds it whole, or GiB to two decimals ("" for none).
    public static func amount(bytes: Int64) -> (amount: String, unit: ByteUnit) {
        guard bytes > 0 else { return ("", .gib) }
        for unit in [ByteUnit.tib, .gib, .mib] where bytes % unit.bytes == 0 {
            return (String(bytes / unit.bytes), unit)
        }
        return (gib(bytes), .gib)
    }

    /// Bytes as GiB to two decimals ("" for none), the way the console shows recovery quotas.
    public static func gib(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "" }
        let value = (Double(bytes) / Double(ByteUnit.gib.bytes) * 100).rounded() / 100
        return value == value.rounded() ? String(Int64(value)) : String(value)
    }

    /// An amount typed in `unit`: 0 for empty, nil when it isn't a non-negative number.
    public static func bytes(_ text: String, unit: ByteUnit = .gib) -> Int64? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return 0 }
        guard let amount = Double(text), amount.isFinite, amount >= 0 else { return nil }
        let bytes = (amount * Double(unit.bytes)).rounded()
        return bytes < Double(Int64.max) ? Int64(bytes) : nil
    }

    /// A whole number typed: nil for empty, `.some(nil)` when it isn't one in `range`.
    public static func whole(_ text: String, in range: ClosedRange<Int64>) -> Int64?? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        guard let value = Int64(text), range.contains(value) else { return .some(nil) }
        return .some(value)
    }

    /// "5m 0s", "1d 0h 0m 0s", "300" or "1h 30m" in seconds; nil when unreadable.
    public static func seconds(interval text: String) -> Int64? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if let plain = Int64(text) { return plain > 0 ? plain : nil }
        var total: Int64 = 0
        for match in text.matches(of: /(\d+)\s*([dhmsDHMS])/) {
            guard let amount = Int64(match.output.1) else { return nil }
            switch match.output.2.lowercased() {
            case "d": total += amount * 86_400
            case "h": total += amount * 3600
            case "m": total += amount * 60
            default: total += amount
            }
        }
        return total > 0 ? total : nil
    }

    /// A decimal amount of money as the daemon takes it ("25", "12.50").
    public static func isMoney(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespaces).wholeMatch(of: /\d{1,12}(\.\d{1,8})?/) != nil
    }
}

// MARK: - General

/// Name, description, quota, names on disk and the active state (`storage.vault.update`).
public struct VaultGeneralDraft: Hashable, Sendable {
    public typealias Payload = Ws.Storage.Vault.Update.Payload

    public var name: String
    public var summary: String
    public var quotaAmount: String
    public var quotaUnit: ByteUnit
    public var slug: String
    public var fuseName: String
    public var isActive: Bool

    public init(_ vault: WsModel.Vault) {
        name = vault.name
        summary = vault.description
        (quotaAmount, quotaUnit) = SettingsText.amount(bytes: vault.quota)
        slug = vault.slug
        fuseName = vault.fuseName ?? ""
        isActive = vault.isActive
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var nameProblem: String? { trimmedName.isEmpty ? "A vault needs a name." : nil }

    public var quotaProblem: String? {
        SettingsText.bytes(quotaAmount, unit: quotaUnit) == nil ? "Enter a size, or leave it empty for no quota." : nil
    }

    public var slugProblem: String? {
        slug.trimmingCharacters(in: .whitespaces).wholeMatch(of: /[a-z0-9][a-z0-9-]{1,61}[a-z0-9]/) == nil
            ? "Use 3–63 lowercase letters, digits or hyphens." : nil
    }

    public var fuseProblem: String? {
        let text = fuseName.trimmingCharacters(in: .whitespaces)
        if text == "." || text == ".." || text.contains(/[\/\\\u{0}]/) {
            return "Use a single folder name: no slashes, not . or .."
        }
        return nil
    }

    public var problem: String? { nameProblem ?? quotaProblem ?? slugProblem ?? fuseProblem }

    /// The patch for what differs from `saved`; nil when nothing does.
    public func payload(saved: WsModel.Vault) -> Payload? {
        var payload = Payload(id: saved.id)
        var changed = false
        if trimmedName != saved.name { payload.name = .value(trimmedName); changed = true }
        let description = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if description != saved.description { payload.description = .value(description); changed = true }
        // A quota the person didn't touch is never re-sent (its text may round).
        let original = SettingsText.amount(bytes: saved.quota)
        if quotaAmount.trimmingCharacters(in: .whitespaces) != original.amount || quotaUnit != original.unit,
           let bytes = SettingsText.bytes(quotaAmount, unit: quotaUnit), bytes != saved.quota {
            payload.quota = .value(bytes)
            changed = true
        }
        let slug = slug.trimmingCharacters(in: .whitespaces)
        if slug != saved.slug { payload.slug = .value(slug); changed = true }
        let fuse = fuseName.trimmingCharacters(in: .whitespaces)
        if fuse != (saved.fuseName ?? "") { payload.fuseName = fuse.isEmpty ? .null : .value(fuse); changed = true }
        if isActive != saved.isActive { payload.isActive = .value(isActive); changed = true }
        return changed ? payload : nil
    }
}

// MARK: - Storage

/// An S3 vault's storage class and upstream encryption. Pointing the vault at another credential or bucket stays in
/// the web console and CLI: existing objects don't move with it.
public struct VaultStorageDraft: Hashable, Sendable {
    public typealias Payload = Ws.Storage.Vault.Update.Payload

    /// "" = the provider's default.
    public var storageTier: String
    public var encryptUpstream: Bool

    public init(_ vault: WsModel.Vault) {
        storageTier = Self.tier(vault)
        encryptUpstream = vault.encryptUpstream ?? true
    }

    static func tier(_ vault: WsModel.Vault) -> String {
        if case .value(let tier) = vault.storageTierID { return tier }
        return ""
    }

    public func payload(saved: WsModel.Vault) -> Payload? {
        var payload = Payload(id: saved.id)
        var changed = false
        let tier = storageTier.trimmingCharacters(in: .whitespaces)
        if tier != Self.tier(saved) { payload.storageTierID = tier.isEmpty ? .null : .value(tier); changed = true }
        if encryptUpstream != (saved.encryptUpstream ?? true) {
            payload.encryptUpstream = .value(encryptUpstream)
            changed = true
        }
        return changed ? payload : nil
    }

    /// Storage classes the daemon knows per provider (the console's `storageTierOptions`); nil: type it.
    public static func tiers(provider: String?) -> [(id: String, title: String)]? {
        switch provider {
        case WsModel.APIKey.Provider.aws:
            [("", "Provider default"), ("standard", "Standard"), ("standard_ia", "Standard-IA")]
        case WsModel.APIKey.Provider.cloudflareR2:
            [("", "Provider default"), ("standard", "Standard"), ("infrequent_access", "Infrequent Access")]
        default: nil
        }
    }
}

// MARK: - Sync

/// An S3 vault's sync policy: schedule, strategy, conflicts, interval, index age and request guardrails.
public struct VaultSyncDraft: Hashable, Sendable {
    public typealias Sync = Ws.Storage.Vault.Update.Payload.Sync

    /// The console's per-run request budget presets; `custom` keeps the saved limits as they are.
    public enum Guardrails: String, CaseIterable, Identifiable, Hashable, Sendable {
        case conservative, balanced, bulk, unlimited, custom
        public var id: Self { self }
    }

    public var enabled: Bool
    public var strategy: String
    public var conflict: String
    public var intervalSeconds: Int64
    public var maxIndexAge: String
    public var guardrails: Guardrails

    public static let defaultInterval: Int64 = 300

    public init(_ policy: WsModel.RemoteSyncPolicy) {
        enabled = policy.enabled
        strategy = policy.strategy
        conflict = policy.conflictPolicy
        intervalSeconds = SettingsText.seconds(interval: policy.interval) ?? Self.defaultInterval
        maxIndexAge = policy.maxRemoteIndexAgeSeconds.map(String.init) ?? ""
        guardrails = Self.preset(policy.s3RequestBudget)
    }

    /// "" = no limit; `.some(nil)` = not whole seconds.
    var indexAge: Int64?? {
        let text = maxIndexAge.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return .some(nil) }
        guard let seconds = Int64(text), seconds >= 0 else { return nil }
        return .some(seconds)
    }

    public var indexAgeProblem: String? { indexAge == nil ? "Whole seconds, or empty for no limit." : nil }

    public func patch(saved: WsModel.RemoteSyncPolicy) -> Sync? {
        var sync = Sync()
        var changed = false
        if enabled != saved.enabled { sync.enabled = enabled; changed = true }
        if strategy != saved.strategy, let value = Sync.Strategy(rawValue: strategy) { sync.strategy = value; changed = true }
        if conflict != saved.conflictPolicy, let value = Sync.ConflictPolicy(rawValue: conflict) {
            sync.conflictPolicy = value
            changed = true
        }
        if intervalSeconds != (SettingsText.seconds(interval: saved.interval) ?? Self.defaultInterval) {
            sync.interval = .integer(max(1, intervalSeconds))
            changed = true
        }
        if let age = indexAge, age != saved.maxRemoteIndexAgeSeconds {
            sync.maxRemoteIndexAgeSeconds = age.map { .value($0) } ?? .null
            changed = true
        }
        if guardrails != .custom, guardrails != Self.preset(saved.s3RequestBudget) {
            sync.s3RequestBudget = Self.budget(guardrails)
            changed = true
        }
        return changed ? sync : nil
    }

    private static let gib: Int64 = 1 << 30

    private static func limits(_ preset: Guardrails) -> [Int64?]? {
        switch preset {
        case .conservative: [10, 100, 100, 100, 20, 100, gib]
        case .balanced: [100, 1000, 1000, 1000, 100, 1000, 10 * gib]
        case .bulk: [1000, 10_000, 10_000, 10_000, 1000, 10_000, 100 * gib]
        case .unlimited: [nil, nil, nil, nil, nil, nil, nil]
        case .custom: nil
        }
    }

    public static func preset(_ budget: WsModel.RemoteSyncPolicy.S3RequestBudget) -> Guardrails {
        let saved: [Int64?] = [budget.listRequests, budget.headRequests, budget.getRequests, budget.putRequests,
                               budget.copyRequests, budget.deleteRequests, budget.downloadedBytes]
        return Guardrails.allCases.first { limits($0) == saved } ?? .custom
    }

    public static func budget(_ preset: Guardrails) -> Sync.S3RequestBudget? {
        guard let l = limits(preset) else { return nil }
        func value(_ limit: Int64?) -> Nullable<Int64> { limit.map { .value($0) } ?? .null }
        return .init(listRequests: value(l[0]), headRequests: value(l[1]), getRequests: value(l[2]),
                     putRequests: value(l[3]), copyRequests: value(l[4]), deleteRequests: value(l[5]),
                     downloadedBytes: value(l[6]))
    }
}

// MARK: - Recovery

/// The daemon's NeedsConfirmation codes for `vault.recovery.update`.
public enum RecoveryConfirmation {
    public static let disclosure = "recovery_versioning_disclosure"
    public static let unpriced = "recovery_versioning_unpriced"
    public static let retentionShorten = "recovery_retention_shorten"
    public static let adoption = "upstream_adoption"

    /// Answered by the cost disclosure (its token, its acknowledgements), never by a plain yes.
    public static let answeredByDisclosure: Set<String> = [disclosure, unpriced]
}

/// Where "Cancel unfinished uploads after" stands for a vault (server #537).
public enum MultipartCleanupState: Hashable, Sendable {
    /// The node's Vaulthalla predates the setting.
    case olderNode
    /// It doesn't apply to this vault (not S3, or a provider without the lifecycle action).
    case notApplicable(String)
    /// Saved days (0 = off), and why it can't be changed here.
    case readOnly(days: Int64, reason: String)
    /// Saved days (0 = off).
    case editable(days: Int64)

    public static let defaultDays: Int64 = 7
    public static let maxDays: Int64 = 365

    public init(_ status: WsModel.RecoveryStatus, isS3: Bool, canConfigureUpstream: Bool) {
        switch status.provider.abortIncompleteMultipartDays {
        case .none:
            self = .olderNode
        case .some(.null):
            self = .notApplicable(isS3
                ? "This vault's provider has no unfinished-upload cleanup Vaulthalla can set."
                : "Applies to S3, R2 and Backblaze B2 vaults.")
        case .some(.value(let days)):
            if !["managed", "adopted"].contains(status.provider.bucketState) {
                self = .readOnly(days: days, reason: "Needs a bucket Vaulthalla manages or has adopted.")
            } else if !canConfigureUpstream {
                self = .readOnly(days: days, reason: "Needs the admin.upstream.configure permission.")
            } else {
                self = .editable(days: days)
            }
        }
    }

    public var isEditable: Bool {
        if case .editable = self { return true }
        return false
    }

    public var savedDays: Int64? {
        switch self {
        case .readOnly(let days, _), .editable(let days): days
        case .olderNode, .notApplicable: nil
        }
    }

    public var availability: SettingAvailability {
        switch self {
        case .editable: .available
        case .readOnly(_, let reason), .notApplicable(let reason): .unavailable(reason)
        case .olderNode:
            .unavailable("This node's Vaulthalla doesn't have this setting yet. Update the server to set it here.")
        }
    }
}

/// Whether the saved "Cancel unfinished uploads after" days are on the bucket's lifecycle rule, as the node last
/// confirmed it (server #549).
public enum MultipartCleanupBucketState: Hashable, Sendable {
    /// The bucket carries the setting.
    case applied
    /// Not on the bucket yet; the server's reason when it gives one (it applies the setting on its own once it can).
    case notApplied(reason: String?)

    /// Nil when there is nothing to say: a node that doesn't report it, no setting for this vault, or the cleanup off.
    public init?(_ status: WsModel.RecoveryStatus) {
        let provider = status.provider
        guard case .some(.value(let days)) = provider.abortIncompleteMultipartDays, days > 0,
              case .some(.value(let applied)) = provider.abortIncompleteMultipartApplied else { return nil }
        if applied {
            self = .applied
            return
        }
        var reason: String?
        if case .some(.value(let text)) = provider.abortIncompleteMultipartReason {
            reason = Self.plain(text)
        }
        self = .notApplied(reason: reason)
    }

    /// The line shown under the setting.
    public var text: String {
        switch self {
        case .applied: "Applied to the bucket."
        case .notApplied(let reason?): "Not applied yet: \(reason)"
        case .notApplied(nil): "Not applied yet."
        }
    }

    /// The server's reason without a lead-in that repeats "not applied yet", ending as a sentence; nil when empty.
    static func plain(_ reason: String) -> String? {
        var text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        for lead in ["not applied yet:", "not applied yet"] where text.lowercased().hasPrefix(lead) {
            text = String(text.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        guard let first = text.first else { return nil }
        text = first.uppercased() + text.dropFirst()
        if let last = text.last, !".!?".contains(last) { text += "." }
        return text
    }
}

/// A vault's recovery settings (`vault.recovery.update`): mode and provider retention, unfinished-upload cleanup,
/// snapshot quota, local versioning and the cost alert.
public struct VaultRecoveryDraft: Hashable, Sendable {
    public typealias Payload = Ws.Vault.Recovery.Update.Payload
    public typealias Mode = WsModel.RecoveryStatus.Mode

    public var mode: String
    /// "30d", "indefinite", another "<n>d" the bucket already has, or "" (unset).
    public var retention: String
    public var multipartOn: Bool
    public var multipartDays: String
    public var snapshotQuota: String
    public var localEnabled: Bool
    public var keepLast: String
    public var maxAgeDays: String
    public var localQuota: String
    public var costAlert: String
    /// The mode the draft was made from: a retention must be chosen only when turning provider versioning on.
    private let savedMode: String

    public init(_ status: WsModel.RecoveryStatus) {
        mode = status.mode
        savedMode = status.mode
        retention = Self.retention(status.provider)
        let days = Self.savedMultipartDays(status)
        multipartOn = (days ?? MultipartCleanupState.defaultDays) > 0
        multipartDays = String(days.flatMap { $0 > 0 ? $0 : nil } ?? MultipartCleanupState.defaultDays)
        snapshotQuota = SettingsText.gib(status.snapshotQuotaBytes)
        let local = status.localVersioning
        localEnabled = local.enabled
        keepLast = local.keepLast.flatMap { $0 > 0 ? String($0) : nil } ?? ""
        maxAgeDays = local.maxAgeDays.flatMap { $0 > 0 ? String($0) : nil } ?? ""
        localQuota = SettingsText.gib(local.quotaBytes)
        costAlert = status.costAlertMonthly?.amount ?? ""
    }

    /// The saved cleanup days (0 = off); nil when the node doesn't have the setting or it doesn't apply.
    static func savedMultipartDays(_ status: WsModel.RecoveryStatus) -> Int64? {
        if case .some(.value(let days)) = status.provider.abortIncompleteMultipartDays { return days }
        return nil
    }

    /// The retention the bucket has now, as one of the choices (or its own "<n>d").
    public static func retention(_ provider: WsModel.RecoveryProviderVersioningState) -> String {
        switch provider.retentionMode {
        case "indefinite": "indefinite"
        case "days": provider.retentionDays.map { "\($0)d" } ?? ""
        default: ""
        }
    }

    /// The console's choices, plus the bucket's own when it is something else.
    public static func retentionChoices(current: String) -> [(value: String, title: String)] {
        var choices: [(value: String, title: String)] = [
            ("30d", "30 days"), ("90d", "90 days"), ("365d", "365 days"), ("indefinite", "Indefinitely"),
        ]
        if !current.isEmpty, !choices.contains(where: { $0.value == current }) {
            choices.append((current, "\(current.dropLast()) days (current)"))
        }
        return choices
    }

    public static func retentionTitle(_ value: String) -> String {
        retentionChoices(current: value).first { $0.value == value }?.title ?? (value.isEmpty ? "Not set" : value)
    }

    /// Whether saving turns provider versioning on: the cost disclosure comes first.
    public func entersProviderVersioning(saved: WsModel.RecoveryStatus) -> Bool {
        mode == Mode.providerVersioning && saved.mode != Mode.providerVersioning
    }

    // MARK: Validation

    public var retentionProblem: String? {
        mode == Mode.providerVersioning && savedMode != Mode.providerVersioning && retention.isEmpty
            ? "Choose how long the provider keeps replaced versions." : nil
    }

    public var multipartProblem: String? {
        multipartValue == nil ? "Whole days from 1 to 365, or Off." : nil
    }

    public var snapshotQuotaProblem: String? {
        SettingsText.bytes(snapshotQuota) == nil ? "A size in GiB, or empty for no snapshot quota." : nil
    }

    public var keepLastProblem: String? { limitProblem(keepLast, max: 10_000) }
    public var maxAgeProblem: String? { limitProblem(maxAgeDays, max: 36_500) }
    public var localQuotaProblem: String? {
        SettingsText.bytes(localQuota) == nil ? "A size in GiB, or empty for no limit." : nil
    }

    public var costAlertProblem: String? {
        let text = costAlert.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || SettingsText.isMoney(text) ? nil : "A non-negative amount, e.g. 25.00, or empty."
    }

    public var problem: String? {
        retentionProblem ?? multipartProblem ?? snapshotQuotaProblem ?? keepLastProblem ?? maxAgeProblem
            ?? localQuotaProblem ?? costAlertProblem
    }

    private func limitProblem(_ text: String, max: Int64) -> String? {
        SettingsText.whole(text, in: 1...max) == .some(nil) ? "A whole number from 1 to \(max), or empty for no limit." : nil
    }

    /// The days to send: 0 when off, nil when invalid.
    var multipartValue: Int64? {
        guard multipartOn else { return 0 }
        guard case .some(.some(let days)) = SettingsText.whole(multipartDays, in: 1...MultipartCleanupState.maxDays) else {
            return nil
        }
        return days
    }

    // MARK: Patch

    /// The patch for what differs from `saved`; nil when nothing does. `multipartEditable`: the cleanup days may be
    /// sent (the node has the setting and lets this account change it).
    public func payload(saved: WsModel.RecoveryStatus, multipartEditable: Bool) -> Payload? {
        let base = Self(saved)
        var payload = Payload(vaultID: saved.vaultID)
        var changed = false

        if mode != saved.mode, let value = Payload.Mode(rawValue: mode) { payload.mode = value; changed = true }
        if mode == Mode.providerVersioning, !retention.isEmpty,
           mode != saved.mode || retention != base.retention {
            payload.providerRetention = .value(.string(retention))
            changed = true
        }
        if multipartEditable, let days = multipartValue, days != Self.savedMultipartDays(saved) {
            payload.abortIncompleteMultipartDays = days
            changed = true
        }
        if snapshotQuota.trimmingCharacters(in: .whitespaces) != base.snapshotQuota,
           let bytes = SettingsText.bytes(snapshotQuota), bytes != (saved.snapshotQuotaBytes ?? 0) {
            payload.snapshotQuotaBytes = bytes
            changed = true
        }
        if let local = localPatch(base: base, saved: saved.localVersioning) {
            payload.localVersioning = local
            changed = true
        }
        let alert = costAlert.trimmingCharacters(in: .whitespaces)
        if alert != base.costAlert.trimmingCharacters(in: .whitespaces) {
            payload.costAlertMonthly = alert
            changed = true
        }
        return changed ? payload : nil
    }

    private func localPatch(base: Self, saved: WsModel.RecoveryLocalVersioningPolicy) -> Payload.LocalVersioning? {
        var patch = Payload.LocalVersioning()
        var changed = false
        if localEnabled != saved.enabled { patch.enabled = localEnabled; changed = true }
        func limit(_ text: String) -> Nullable<Int64> {
            if case .some(.some(let value)) = SettingsText.whole(text, in: 1...Int64.max) { return .value(value) }
            return .null
        }
        if keepLast.trimmingCharacters(in: .whitespaces) != base.keepLast { patch.keepLast = limit(keepLast); changed = true }
        if maxAgeDays.trimmingCharacters(in: .whitespaces) != base.maxAgeDays {
            patch.maxAgeDays = limit(maxAgeDays)
            changed = true
        }
        if localQuota.trimmingCharacters(in: .whitespaces) != base.localQuota,
           let bytes = SettingsText.bytes(localQuota), bytes != (saved.quotaBytes ?? 0) {
            patch.quotaBytes = bytes > 0 ? .value(bytes) : .null
            changed = true
        }
        return changed ? patch : nil
    }

    // MARK: Cost disclosure

    /// Every acknowledgement the disclosure needs before provider versioning is enabled: the disclosure itself, the
    /// codes the daemon lists, and unpriced costs whenever the report isn't priced (the console's DisclosureDialog).
    public static func acknowledgements(_ disclosure: WsModel.RecoveryDisclosure) -> [String] {
        var codes = [RecoveryConfirmation.disclosure]
        for code in disclosure.requiredAcknowledgements where !codes.contains(code) { codes.append(code) }
        if !disclosure.report.priced, !codes.contains(RecoveryConfirmation.unpriced) {
            codes.append(RecoveryConfirmation.unpriced)
        }
        return codes
    }

    public static func acknowledgementText(_ code: String) -> String {
        switch code {
        case RecoveryConfirmation.disclosure:
            "I have read this disclosure. Versioning adds recurring storage charges billed by the provider, and these figures are estimates, not a provider invoice."
        case RecoveryConfirmation.unpriced:
            "I accept recurring charges for retained versions that Vaulthalla can't estimate for this bucket."
        case RecoveryConfirmation.adoption:
            "Vaulthalla may adopt this bucket and manage its versioning and its own lifecycle rule."
        case RecoveryConfirmation.retentionShorten:
            "I understand the shorter retention permanently deletes older versions sooner."
        default:
            "I acknowledge: \(code)"
        }
    }

    /// `payload` carrying the disclosure's token and the acknowledgements the person ticked.
    public static func enabling(_ payload: Payload, token: String, acknowledged: Set<String>) -> Payload {
        var payload = payload
        payload.mode = .providerVersioning
        payload.disclosureToken = token
        if acknowledged.contains(RecoveryConfirmation.unpriced) { payload.acceptUnpriced = true }
        if acknowledged.contains(RecoveryConfirmation.adoption) { payload.acceptAdoption = true }
        if acknowledged.contains(RecoveryConfirmation.retentionShorten) { payload.acceptRetentionShortening = true }
        return payload
    }
}
