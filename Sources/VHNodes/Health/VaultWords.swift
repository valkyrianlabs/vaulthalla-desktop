public import Foundation
public import VHContract
import VHCore

/// What each row of a vault's page says for its readings.
public struct VaultWords: Sendable {
    public var now: Date
    public var calendar: Calendar
    public var locale: Locale

    public init(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) {
        self.now = now
        self.calendar = calendar
        self.locale = locale
    }

    // MARK: Parts

    private func moment(_ epoch: Int64) -> String {
        FindingWords.moment(Date(timeIntervalSince1970: TimeInterval(epoch)), now: now, calendar: calendar, locale: locale)
    }

    private func number(_ value: Int64) -> String { value.formatted(.number.locale(locale)) }

    private func count(_ value: Int64, _ one: String, _ many: String? = nil) -> String {
        "\(number(value)) \(value == 1 ? one : many ?? one + "s")"
    }

    private func size(_ bytes: Int64) -> String { ByteSize.text(bytes, locale: locale) }

    /// The server's own status words, as the console tells them apart.
    static func state(_ status: String) -> HealthState {
        switch status.lowercased() {
        case "healthy", "ok", "idle", "normal", "ready", "info", "syncing", "success": .healthy
        case "warning", "warn", "degraded", "pressured", "stale": .warning
        case "error", "critical", "failed", "saturated", "failing", "stalled", "diverged", "overdue": .critical
        default: .unknown
        }
    }

    /// The row while a reading it can't do without isn't there; nil: no such row for this viewer.
    private func missing<T>(_ check: VaultCheck, _ reading: VaultReading<T>, nothing: String) -> VaultCheckRow? {
        switch reading {
        case .value, .hidden: nil
        case .loading: VaultCheckRow(check: check, state: nil)
        case .none: VaultCheckRow(check: check, state: .idle, fact: nothing)
        case .failed(let why):
            VaultCheckRow(check: check, state: .unknown, fact: "The server couldn’t say", reasons: [.init(why)], hasFailed: true)
        }
    }

    func row(_ check: VaultCheck, _ subject: VaultHealth.Subject, _ readings: VaultReadings, syncing: String?) -> VaultCheckRow? {
        switch check {
        case .sync: sync(subject, readings, syncing: syncing)
        case .storage: storage(subject, readings)
        case .activity: activity(readings)
        case .protection: protection(readings)
        case .shares: shares(readings)
        case .cost: cost(readings)
        }
    }

    // MARK: Sync

    private func sync(_ subject: VaultHealth.Subject, _ readings: VaultReadings, syncing: String?) -> VaultCheckRow? {
        guard subject.hasBucket else {
            return VaultCheckRow(check: .sync, state: .idle, fact: "No bucket. Its files are on this server only")
        }
        guard let sync = readings.sync.value else { return missing(.sync, readings.sync, nothing: "No run is on record yet") }
        let moved = sync.bytesUp24h + sync.bytesDown24h
        let figure = "\(size(moved)) in 24 hours"
        let reasons = reasons(sync)
        let state = Self.state(sync.overallStatus)
        if state == .critical || state == .warning {
            return VaultCheckRow(check: .sync, state: state, fact: reasons.first?.text ?? "The server marked it, without saying why",
                                 figure: figure, reasons: reasons)
        }
        if !sync.syncEnabled {
            return VaultCheckRow(check: .sync, state: .idle, fact: "Sync is off", figure: sync.lastSuccessAt.map { "Last success \(moment($0))" })
        }
        guard let last = sync.lastSuccessAt else {
            return VaultCheckRow(check: .sync, state: state == .unknown ? .idle : state, fact: syncing ?? "No run is on record yet", figure: figure)
        }
        return VaultCheckRow(check: .sync, state: state, fact: syncing ?? (sync.overallStatus == "syncing" ? "Syncing now" : "Last success \(moment(last))"),
                             figure: figure)
    }

    /// Why the sync is in its state: the console's `statusReasons`.
    private func reasons(_ sync: WsModel.VaultSyncHealth) -> [VaultReason] {
        let over = sync.latestEvent?.status == "success"
        let next = "The next run tries again by itself. If it keeps failing, check the bucket and its credential."
        switch sync.overallStatus {
        case "stalled":
            if over {
                return [.init(sync.stalledRunCount > 0
                    ? "The last run succeeded. \(count(sync.stalledRunCount, "earlier run")) that stopped \(sync.stalledRunCount == 1 ? "is" : "are") still on record."
                    : "The last run succeeded. An earlier one never said that it ended.")]
            }
            return [sync.lastStallReason.flatMap(stop) ?? .init("A run gives no sign of life.", advice: next, place: .syncSettings)]
        case "error":
            let said = [sync.lastErrorMessage, sync.lastErrorCode].compactMap(\.self).first { !$0.isEmpty }.flatMap(stop)
            return [
                said.map { reason in
                    VaultReason((over ? "Before the last run, which succeeded: " : "") + reason.text, advice: reason.advice ?? next,
                                place: reason.place ?? .syncSettings)
                },
                sync.failedOps24h > 0 ? VaultReason("\(count(sync.failedOps24h, "sync operation")) failed in 24 hours.") : nil,
            ].compactMap(\.self).nonEmpty ?? [.init("The last run failed.", advice: next, place: .syncSettings)]
        case "diverged":
            return [.init("The vault and its bucket don’t hold the same files.",
                          advice: "The sync page lists what is missing where.", place: .syncPage)]
        case "warning":
            return [
                sync.conflictCountOpen > 0 ? VaultReason("\(count(sync.conflictCountOpen, "conflict")) to decide about.",
                                                         advice: "Nothing is overwritten until you choose which version to keep.", place: .conflicts) : nil,
                sync.errorCount24h > 0 ? VaultReason("\(count(sync.errorCount24h, "run")) failed in 24 hours, the last one succeeded.")
                    : sync.errorCount7d > 0 ? VaultReason("\(count(sync.errorCount7d, "run")) failed in 7 days, the last one succeeded.")
                    : sync.failedOps24h > 0 ? VaultReason("\(count(sync.failedOps24h, "sync operation")) failed in 24 hours, the last run succeeded.") : nil,
                sync.remoteIndexStale ? VaultReason("What is known of the bucket is older than it may be.") : nil,
                sync.s3BudgetUnlimitedLegacy ? VaultReason("No limit is set under Request guardrails, so a run may send any number of requests.",
                                                           place: .syncSettings) : nil,
                sync.retryCount24h > 0 && sync.errorCount24h == 0
                    ? VaultReason("\(count(sync.retryCount24h, "retry", "retries")) in 24 hours.") : nil,
            ].compactMap(\.self)
        default:
            return []
        }
    }

    /// What stopped a run, in the server's words. The limit on requests is the vault's own setting, so it is named.
    private func stop(_ said: String) -> VaultReason? {
        guard !said.isEmpty else { return nil }
        if let match = said.wholeMatch(of: /S3 (?:multipart upload )?request budget exceeded for (\w+)/) {
            return .init("It reached this vault’s limit of \(match.1) requests in one run.",
                         advice: "The limits are under Request guardrails.", place: .syncSettings)
        }
        return .init(said.prefix(1).uppercased() + said.dropFirst())
    }

    // MARK: Storage

    private func storage(_ subject: VaultHealth.Subject, _ readings: VaultReadings) -> VaultCheckRow? {
        let capacity = readings.base.value?.capacity
        let backend = readings.storage.value
        guard capacity != nil || backend != nil else {
            if readings.base.isLoading || readings.storage.isLoading { return VaultCheckRow(check: .storage, state: nil) }
            return missing(.storage, readings.base, nothing: "Not measured yet") ?? missing(.storage, readings.storage, nothing: "Not measured yet")
        }
        // Its state is the backend's: unsettled until that answered, unless this viewer never gets to see it.
        let state: HealthState? = readings.storage.isLoading ? nil : readings.storage.failure != nil ? .unknown
            : backend.map { !$0.active && $0.backendStatus != "error" ? .idle : Self.state($0.backendStatus) } ?? .healthy
        let used = capacity?.logicalSize ?? backend?.vaultSizeBytes
        let figure = used.map(size)
        let reasons = backend.map { reasons($0) } ?? []
        if state == .warning || state == .critical {
            return VaultCheckRow(check: .storage, state: state, fact: reasons.first?.text ?? "The server marked it, without saying why",
                                 figure: figure, reasons: reasons)
        }
        let quota = backend.map(\.quotaBytes) ?? subject.quota
        let fact: String = if let backend, !backend.active {
            "The vault is inactive"
        } else if let capacity, capacity.fileCount == 0 {
            "No files yet"
        } else if quota > 0, let used {
            "\((Double(used) / Double(quota)).formatted(.percent.precision(.fractionLength(0)).locale(locale))) of its \(size(quota)) quota"
        } else if let capacity {
            "\(count(capacity.fileCount, "file")) in \(count(capacity.directoryCount, "folder"))"
        } else {
            "No quota"
        }
        return VaultCheckRow(check: .storage, state: state, fact: fact, figure: figure,
                             reasons: readings.storage.failure.map { [.init($0)] } ?? [], hasFailed: readings.storage.failure != nil)
    }

    private func reasons(_ backend: WsModel.StorageVaultBackendStats) -> [VaultReason] {
        let said = backend.lastProviderError ?? ""
        let isShort = backend.minFreeSpaceOk == false
        return [
            said.isEmpty ? nil : VaultReason(said.prefix(1).uppercased() + said.dropFirst(), place: .storageSettings),
            said.isEmpty && backend.backendStatus == "error" ? VaultReason("Its storage isn’t running on the server.") : nil,
            isShort && backend.quotaBytes > 0
                ? VaultReason("Its quota of \(size(backend.quotaBytes)) is as good as used up.",
                              advice: "Remove files, or change the quota in the vault’s settings.", place: .settings) : nil,
            isShort && backend.quotaBytes <= 0
                ? VaultReason(backend.freeSpaceBytes.map { "\(size($0)) free on its disk, below the minimum." } ?? "Free space is below the minimum.",
                              advice: "Free some space on the server’s disk.") : nil,
            (backend.bucket ?? "").isEmpty && backend.type.lowercased() == "s3"
                ? VaultReason("No bucket is set.", place: .storageSettings) : nil,
        ].compactMap(\.self)
    }

    // MARK: Activity

    private func activity(_ readings: VaultReadings) -> VaultCheckRow? {
        let (activity, operations) = (readings.activity.value, readings.operations.value)
        guard activity != nil || operations != nil else {
            if readings.activity.isLoading || readings.operations.isLoading { return VaultCheckRow(check: .activity, state: nil) }
            return missing(.activity, readings.activity, nothing: "Nothing recorded yet")
                ?? missing(.activity, readings.operations, nothing: "Nothing recorded yet")
        }
        let changes = activity.map { $0.uploads24h + $0.deletes24h + $0.renames24h + $0.moves24h + $0.copies24h + $0.restores24h }
        let figure = changes.map { "\(count($0, "change")) in 24 hours" }
        let queue = operations.map { Self.state($0.overallStatus) } ?? .healthy
        if let operations, queue == .warning || queue == .critical {
            let reasons = reasons(operations)
            return VaultCheckRow(check: .activity, state: queue, fact: reasons.first?.text ?? "The server marked it, without saying why",
                                 figure: figure, reasons: reasons)
        }
        guard !readings.activity.isLoading, !readings.operations.isLoading else { return VaultCheckRow(check: .activity, state: nil) }
        let running = (operations?.inProgressOperations ?? 0) + (operations?.pendingOperations ?? 0)
        guard let activity, let changes else {
            return VaultCheckRow(check: .activity, state: running > 0 ? .healthy : .idle,
                                 fact: running > 0 ? "\(count(running, "operation")) under way"
                                     : readings.activity == .none ? "Nothing recorded yet" : "Nothing is running")
        }
        if changes == 0 {
            return VaultCheckRow(check: .activity, state: .idle,
                                 fact: activity.lastActivityAt.map { "Last activity \(moment($0))" } ?? "Nothing recorded yet", figure: figure)
        }
        let kinds = [(activity.uploads24h, "upload"), (activity.deletes24h, "delete"), (activity.moves24h, "move"),
                     (activity.renames24h, "rename"), (activity.restores24h, "restore")]
        // The two there were most of: the detail has them all.
        let said = (kinds.filter { $0.0 > 0 }.map { ($0.0, count($0.0, $0.1)) }
            + (activity.copies24h > 0 ? [(activity.copies24h, count(activity.copies24h, "copy", "copies"))] : []))
            .sorted { $0.0 > $1.0 }.prefix(2).map(\.1)
        return VaultCheckRow(check: .activity, state: .healthy, fact: said.joined(separator: ", "), figure: figure)
    }

    private func reasons(_ operations: WsModel.OperationStats) -> [VaultReason] {
        let failed = operations.failedOperations24h + operations.failedShareUploads24h
        let stuck = operations.stalledOperations + operations.stalledShareUploads
        let last = operations.recentOperationErrors.first { $0.error?.isEmpty == false }?.error
        return [
            stuck > 0 ? VaultReason("\(count(stuck, "operation")) \(stuck == 1 ? "has" : "have") not moved for \(FindingWords.duration(operations.staleThresholdSeconds)).") : nil,
            failed > 0 ? VaultReason("\(count(failed, "operation")) failed in 24 hours.",
                                     advice: last.map { "The latest: \($0)" }) : nil,
        ].compactMap(\.self)
    }

    // MARK: Protection and recovery

    private func protection(_ readings: VaultReadings) -> VaultCheckRow? {
        let all = [readings.security.isLoading, readings.recovery.isLoading, readings.key.isLoading]
        let (security, recovery, key) = (readings.security.value, readings.recovery.value, readings.key.value)
        guard security != nil || recovery != nil || key != nil else {
            if all.contains(true) { return VaultCheckRow(check: .protection, state: nil) }
            return missing(.protection, readings.security, nothing: "Not measured yet")
                ?? missing(.protection, readings.recovery, nothing: "Not measured yet")
                ?? missing(.protection, readings.key, nothing: "Not measured yet")
        }
        var reasons: [(state: HealthState, reason: VaultReason)] = []
        if let key, key.state == .critical || key.state == .warning {
            reasons.append((key.state, .init(key.fact, advice: key.detail, place: .recoveryKeys)))
        }
        if let security {
            let state = Self.state(security.overallStatus)
            reasons += self.reasons(security).map { (state == .unknown ? .warning : state, $0) }
        }
        reasons += (recovery?.warnings ?? []).map { (.warning, .init($0)) }
        if let recovery, recovery.backlog.failing > 0 {
            reasons.append((.warning, .init("\(count(recovery.backlog.failing, "version")) can’t be written to the recovery store.")))
        }
        let figure = recovery.map { $0.mode == WsModel.RecoveryStatus.Mode.off ? "Recovery off" : $0.modeText }
        if let worst = HealthState.worst(reasons.map(\.state)), worst == .critical || worst == .warning {
            let sorted = reasons.enumerated().sorted { ($0.element.state.order, $0.offset) < ($1.element.state.order, $1.offset) }
                .map(\.element.reason)
            return VaultCheckRow(check: .protection, state: worst, fact: sorted[0].text, figure: figure, reasons: sorted)
        }
        guard !all.contains(true) else { return VaultCheckRow(check: .protection, state: nil) }
        let encrypted = security.map { $0.encryptionStatus == "encrypted" ? "Encrypted" : $0.fileCount == 0 ? "Nothing to encrypt yet" : nil } ?? nil
        let facts = [encrypted, key.map { $0.state == .healthy ? (encrypted == nil ? $0.fact : $0.fact.prefix(1).lowercased() + $0.fact.dropFirst()) : nil } ?? nil]
            .compactMap(\.self)
        let isKnown = security.map { Self.state($0.overallStatus) != .unknown || $0.fileCount == 0 } ?? true
        return VaultCheckRow(check: .protection, state: isKnown ? .healthy : .unknown,
                             fact: facts.isEmpty ? "The server doesn’t say how its files are encrypted" : facts.joined(separator: ", "), figure: figure)
    }

    private func reasons(_ security: WsModel.VaultSecurity) -> [VaultReason] {
        let (denied, limited) = (security.unauthorizedAccessAttempts24h, security.rateLimitedAttempts24h)
        return [
            security.filesUnknownKeyVersion > 0
                ? VaultReason("\(count(security.filesUnknownKeyVersion, "file")) \(security.filesUnknownKeyVersion == 1 ? "has" : "have") no key version on record.") : nil,
            denied > 0 ? VaultReason("Share links refused \(count(denied, "request")) in 24 hours.",
                                     advice: security.lastDeniedAccessReason.flatMap { $0.isEmpty ? nil : "The last refusal: \($0)" }, place: .shares) : nil,
            limited > 0 ? VaultReason("Share links throttled \(count(limited, "request")) in 24 hours.", place: .shares) : nil,
            security.filesLegacyKeyVersion > 0
                ? VaultReason("\(count(security.filesLegacyKeyVersion, "file")) still \(security.filesLegacyKeyVersion == 1 ? "uses" : "use") an older key.",
                              advice: "They stay readable while that key is kept.", place: .recoveryKeys) : nil,
        ].compactMap(\.self)
    }

    // MARK: Share links

    private func shares(_ readings: VaultReadings) -> VaultCheckRow? {
        guard let shares = readings.shares.value else { return missing(.shares, readings.shares, nothing: "No active links") }
        guard shares.activeLinks > 0 else { return VaultCheckRow(check: .shares, state: .idle, fact: "No active links") }
        let open = shares.publicLinks > 0 ? ", \(number(shares.publicLinks)) public" : ""
        return VaultCheckRow(check: .shares, state: .healthy, fact: count(shares.activeLinks, "active link") + open,
                             figure: "\(count(shares.downloads24h, "download")) in 24 hours")
    }

    // MARK: Cost

    /// Only where the server gives a price, or a budget has something to say.
    private func cost(_ readings: VaultReadings) -> VaultCheckRow? {
        guard let stats = readings.pricing.value else {
            // Whether there is a price at all isn't known yet, so nothing is promised.
            return nil
        }
        let spent = CostText.money(stats.currentMonthlySpend, stats.currency, locale: locale)
        let projected = CostText.money(stats.projectedMonthlySpend, stats.currency, locale: locale).map { "\($0) projected" }
        let reasons: [(HealthState, VaultReason)] = [
            stats.blockedSyncs24h > 0
                ? (.critical, VaultReason("Budgets blocked \(count(stats.blockedSyncs24h, "sync")) in the last 24 hours.", place: .cost)) : nil,
            stats.criticalNotifications > 0
                ? (.critical, VaultReason("\(count(stats.criticalNotifications, "critical budget alert")) \(stats.criticalNotifications == 1 ? "waits" : "wait") to be acknowledged.", place: .cost)) : nil,
            stats.warningNotifications > 0
                ? (.warning, VaultReason("\(count(stats.warningNotifications, "budget warning")) \(stats.warningNotifications == 1 ? "waits" : "wait") to be acknowledged.", place: .cost)) : nil,
        ].compactMap(\.self)
        if let worst = reasons.first {
            return VaultCheckRow(check: .cost, state: worst.0, fact: worst.1.text, figure: spent.map { "\($0) this month" }, reasons: reasons.map(\.1))
        }
        guard let spent else { return nil }
        return VaultCheckRow(check: .cost, state: .healthy, fact: "\(spent) spent this month", figure: projected)
    }
}

extension Array {
    fileprivate var nonEmpty: Self? { isEmpty ? nil : self }
}

/// Money as the server's pricing commands give it: a decimal text with the catalog's precision, and a currency.
public enum CostText {
    /// nil when there is no amount to show. Cents, unless the amount is smaller than a cent: then enough digits to be honest
    /// about it (the web's `formatMoney`).
    public static func money(_ amount: String?, _ currency: String?, locale: Locale = .current) -> String? {
        guard let text = amount?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        else { return nil }
        let code = currency.flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? "USD"
        let magnitude = abs(NSDecimalNumber(decimal: value).doubleValue)
        let digits = magnitude == 0 || magnitude >= 0.01 ? 2 : min(8, max(2, Int(-floor(log10(magnitude))) + 2))
        return value.formatted(.currency(code: code).precision(.fractionLength(digits)).locale(locale))
    }
}
