public import Foundation
public import VHContract
import VHCore

/// A figure in the detail of a vault's row.
public struct VaultFigure: Sendable, Hashable {
    public var term: String
    public var value: String
}

/// The figures a row's detail adds to what its line says: the web console's, in the same words (`vaults/overview/CheckPanel.tsx`).
/// One the server didn't measure is left out, never shown as nothing.
extension VaultWords {
    private func figures(_ items: [(String, String?)]) -> [VaultFigure] {
        items.compactMap { term, value in value.map { VaultFigure(term: term, value: $0) } }
    }

    private func milliseconds(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(value < 10 ? 0...1 : 0...0)).locale(locale))) ms"
    }

    private func kept(days: Int64) -> String? { days > 0 ? "kept \(count(days, "day"))" : nil }

    private func line(_ parts: String?...) -> String { parts.compactMap(\.self).joined(separator: ", ") }

    public func syncFigures(_ sync: WsModel.VaultSyncHealth) -> [VaultFigure] {
        let queue = [(sync.runningRunCount, "running"), (sync.pendingRunCount, "waiting"), (sync.stalledRunCount, "stalled")]
            .filter { $0.0 > 0 }.map { "\(number($0.0)) \($0.1)" }
        return figures([
            ("Queue", queue.isEmpty ? "Empty" : queue.joined(separator: ", ")),
            ("Failed runs", line("\(number(sync.errorCount24h)) in 24 hours", sync.errorCount7d > sync.errorCount24h ? "\(number(sync.errorCount7d)) in 7 days" : nil)),
            ("Failed operations", "\(number(sync.failedOps24h)) in 24 hours"),
            ("Retries", "\(number(sync.retryCount24h)) in 24 hours"),
        ])
    }

    public func storageFigures(_ backend: WsModel.StorageVaultBackendStats) -> [VaultFigure] {
        figures([
            ("Free", backend.freeSpaceBytes.map { line(size($0), backend.minFreeSpaceOk == false ? "below the minimum" : nil) }),
            ("Bucket latency", backend.providerLatencyAvgMs.map { average in
                line("\(milliseconds(average)) on average", backend.providerLatencyMaxMs.map { "at most \(milliseconds($0))" })
            }),
            ("Bucket errors", backend.providerErrorsTotal.map { errors in
                line(number(errors) + (backend.providerOpsTotal.map { " of \(count($0, "request"))" } ?? ""))
            }),
        ])
    }

    public func retentionFigures(_ retention: WsModel.RetentionStats) -> [VaultFigure] {
        func late(_ value: Int64) -> String? { value > 0 ? "\(number(value)) past \(value == 1 ? "its" : "their") time" : nil }
        let trash = retention.trashedFilesCount
        return figures([
            ("In trash", trash == 0 ? "Empty" : line(count(trash, "file"), size(retention.trashedBytesTotal), late(retention.trashedFilesPastRetentionCount))),
            ("Trash is kept", (retention.trashKeepSeconds.map { $0 > 0 ? FindingWords.duration($0) : nil } ?? nil)
                ?? (retention.trashRetentionDays > 0 ? count(retention.trashRetentionDays, "day") : nil)),
            ("Cached files", line(number(retention.cacheEntriesTotal), size(retention.cacheBytesTotal), late(retention.cacheEntriesExpired))),
            ("Sync history", line(count(retention.syncEventsTotal, "entry", "entries"), kept(days: retention.syncEventRetentionDays),
                                  late(retention.syncEventsPastRetentionCount))),
            ("Audit trail", line(count(retention.auditLogEntriesTotal, "entry", "entries"), kept(days: retention.auditLogRetentionDays),
                                 late(retention.auditLogEntriesPastRetentionCount))),
        ])
    }

    public func encryptionFigures(_ security: WsModel.VaultSecurity) -> [VaultFigure] {
        let isChecked = !["", "not_available", "unknown"].contains(security.integrityCheckStatus)
        let status = security.integrityCheckStatus.replacing("_", with: " ")
        let wrong = security.checksumMismatchCount ?? 0
        return figures([
            ("On older keys", security.fileCount == 0 ? nil
                : security.filesLegacyKeyVersion == 0 ? "None" : "\(number(security.filesLegacyKeyVersion)) of \(count(security.fileCount, "file"))"),
            ("Integrity check", isChecked ? line(status.prefix(1).uppercased() + status.dropFirst(), security.lastIntegrityCheckAt.map(moment),
                                                 wrong > 0 ? "\(count(wrong, "file")) \(wrong == 1 ? "doesn’t" : "don’t") match" : nil)
                : "Not measured by this server"),
        ])
    }

    /// The scheduled backup to the vault's bucket.
    public func backupFigures(_ backup: WsModel.VaultRecoveryStats) -> [VaultFigure] {
        guard backup.backupPolicyPresent else { return figures([("Scheduled backup", "Not set up")]) }
        guard backup.backupEnabled else {
            return figures([("Scheduled backup", "Switched off"), ("Last backup", backup.lastSuccessAt.map(moment))])
        }
        let missed = backup.missedBackupCountEstimate ?? 0
        return figures([
            ("Scheduled backup", backup.backupIntervalSeconds > 0 ? "Every \(FindingWords.duration(backup.backupIntervalSeconds))" : "On"),
            ("Last backup", backup.lastSuccessAt.map(moment) ?? "None yet"),
            ("Next due", backup.nextExpectedBackupAt.map { due in
                TimeInterval(due) < now.timeIntervalSince1970 ? "Overdue since \(moment(due))" : moment(due)
            }),
            ("Missed", missed > 0 ? "About \(count(missed, "backup"))" : nil),
        ])
    }

    public func costFigures(_ stats: WsModel.PriceBudgetDashboardStats) -> [VaultFigure] {
        figures([
            ("Budgets", number(stats.activePolicies)),
            ("Blocked syncs", "\(number(stats.blockedSyncs24h)) in 24 hours"),
            ("Budget alerts", stats.warningNotifications + stats.criticalNotifications == 0 ? "None" : line(
                stats.criticalNotifications > 0 ? "\(number(stats.criticalNotifications)) critical" : nil,
                stats.warningNotifications > 0 ? count(stats.warningNotifications, "warning") : nil)),
            ("Overrides waiting", stats.pendingOverrides > 0 ? number(stats.pendingOverrides) : nil),
        ])
    }
}
