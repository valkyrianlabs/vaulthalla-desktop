#if DEBUG
import Foundation
import VHContract
import VHNodes
import VHTransport

/// PREVIEW DATA for a vault's page (`-VHDebugVaultPage <id>`): what "Home lab" says of each preview vault. Media Archive (4) is
/// well, Family Photos (1) has no bucket, Offsite Backup (3) has conflicts to decide about, Scratch (5) is inactive.
///
/// `-VHDebugVaultScene` makes it `denied` (a role that may not read the statistics), `part` (one that may not see shares and
/// costs), `older` (a server with few of the commands) or `new` (a vault with nothing in it). `-VHDebugHealth vault` is a vault
/// whose sync fails, with the finding about it; `quiet`, `loading` and `unreachable` are as on the Overview.
nonisolated enum VaultPagePreviewData: PreviewFeature {
    enum Scene: String { case denied, part, older, new }

    static let scene = UserDefaults.standard.string(forKey: "VHDebugVaultScene").flatMap(Scene.init)

    private static var now: Int64 { PreviewData.now }
    private static var fails: Bool { HealthScene.current == .vault }
    /// Only then, so other pages' pictures stay as they were.
    private static let isShown = UserDefaults.standard.string(forKey: "VHDebugVaultPage") != nil
    /// With a page that has nothing to report, Media Archive's key is in order too.
    static let isWell = isShown && HealthScene.current != nil && HealthScene.current != .vault
    private static var isNew: Bool { scene == .new }

    /// Not in this server.
    static func lacks(_ command: String) -> Bool {
        scene == .older && (command.hasPrefix("stats.vault.") && command != "stats.vault.activity" || command.hasPrefix("health."))
    }

    static func hold(_ command: WsCommand) throws(WsError) {
        if lacks(command.rawValue) { throw .unknownCommand("Unknown command: \(command.rawValue)") }
        let own = command.rawValue.hasPrefix("stats.vault") || command == .vaultRecoveryStatus || command == .storageVaultRemovePlan
        let hidden = switch scene {
        case .denied: own || command.rawValue.hasPrefix("health.") || command.rawValue.hasPrefix("vault.keys.")
        case .part: command == .statsVaultShares || command == .statsVaultPricing
        default: false
        }
        if hidden { throw .denied("Permission denied: you can't see this vault's statistics.") }
    }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport) throws(WsError) -> Any? {
        let id: Int64? = switch payload {
        case let ask as Ws.Stats.Vault.Sync.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Storage.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Activity.Payload: isNew || isShown ? ask.vaultID : nil
        case let ask as Ws.Stats.Vault.Operations.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Security.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Shares.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Pricing.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Retention.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Recovery.Payload: ask.vaultID
        case let ask as Ws.Stats.Vault.Trends.Payload: ask.vaultID
        default: nil
        }
        guard let id else { return nil }
        guard transport.scenario == .full else { throw .denied("Permission denied: you don't own this vault.") }
        return switch command {
        case .statsVaultSync: Ws.Stats.Vault.Sync.Response(stats: sync(id))
        case .statsVaultStorage: Ws.Stats.Vault.Storage.Response(stats: storage(id))
        case .statsVaultActivity: Ws.Stats.Vault.Activity.Response(stats: isNew ? nil : activity(id))
        case .statsVaultOperations: Ws.Stats.Vault.Operations.Response(stats: operations(id))
        case .statsVaultSecurity: Ws.Stats.Vault.Security.Response(stats: security(id))
        case .statsVaultShares: Ws.Stats.Vault.Shares.Response(stats: shares(id))
        case .statsVaultPricing: Ws.Stats.Vault.Pricing.Response(stats: pricing(id))
        case .statsVaultRetention: Ws.Stats.Vault.Retention.Response(stats: retention(id))
        case .statsVaultRecovery: Ws.Stats.Vault.Recovery.Response(stats: backup(id))
        case .statsVaultTrends: Ws.Stats.Vault.Trends.Response(
            stats: trends(id, hours: (payload as? Ws.Stats.Vault.Trends.Payload)?.windowHours ?? 168))
        default: nil
        }
    }

    // MARK: Readings

    private static func sync(_ id: Int64) -> WsModel.VaultSyncHealth {
        let bad = id == 3 && fails, torn = id == 3 && HealthScene.current == nil
        let up: Int64 = isNew ? 0 : id == 4 ? 21_400_000_000 : 1_200_000_000
        return .init(
            vaultID: id, overallStatus: isNew ? "unknown" : bad ? "error" : torn ? "warning" : "healthy",
            currentState: isNew ? "unknown" : bad ? "error" : "idle", syncEnabled: true, syncIntervalSeconds: 900,
            s3BudgetUnlimitedLegacy: false, lastSuccessAt: isNew ? nil : bad ? now - 31 * 3_600 : now - 540, activeRunCount: 0,
            pendingRunCount: 0, runningRunCount: 0, stalledRunCount: 0, errorCount24h: bad ? 14 : torn ? 2 : 0,
            errorCount7d: bad ? 19 : torn ? 2 : 0, failedOps24h: bad ? 42 : 0, failedOps7d: bad ? 57 : 0, retryCount24h: bad ? 14 : 0,
            retryCount7d: 0, conflictCountOpen: torn ? 2 : 0, conflictCount24h: 0, conflictCount7d: 0, bytesUp24h: bad ? 0 : up,
            bytesDown24h: bad || isNew ? 0 : 310_000_000, bytesTotal24h: bad ? 0 : up + 310_000_000, bytesUp7d: 0, bytesDown7d: 0,
            bytesTotal7d: 0, avgThroughputBytesPerSec24h: 0, peakThroughputBytesPerSec24h: 0, divergenceDetected: false,
            hashMismatch: false, remoteIndexObjectCount: 0, remoteIndexStale: false,
            lastErrorCode: bad ? "AccessDenied" : nil, lastErrorMessage: bad ? "AccessDenied: the bucket refused the credential" : nil,
            checkedAt: now)
    }

    private static func size(_ id: Int64) -> Int64 { PreviewData.storage.vaults.first { $0.vaultID == id }?.vaultSizeBytes ?? 0 }

    private static func storage(_ id: Int64) -> WsModel.StorageBackendStats {
        var stats = PreviewData.storage
        stats.vaults = stats.vaults.filter { $0.vaultID == id }.map { vault in
            var vault = vault
            vault.quotaBytes = PreviewData.vaults.first { $0.id == id }?.quota ?? 0
            vault.minFreeSpaceOk = true
            if vault.type == "s3" {
                (vault.providerLatencyAvgMs, vault.providerLatencyMaxMs) = (84, 1_310)
                (vault.providerOpsTotal, vault.providerErrorsTotal) = (18_402, 3)
            }
            vault.backendStatus = vault.active ? "healthy" : "degraded"
            return vault
        }
        return stats
    }

    private static func operations(_ id: Int64) -> WsModel.OperationStats {
        let failed: Int64 = id == 3 && fails ? 3 : 0
        return .init(
            vaultID: id, scope: "vault", overallStatus: failed > 0 ? "warning" : "healthy", staleThresholdSeconds: 900,
            pendingOperations: 0, inProgressOperations: 0, failedOperations24h: failed, cancelledOperations24h: 0, stalledOperations: 0,
            operationsByType: [:], operationsByStatus: [:], activeShareUploads: 0, stalledShareUploads: 0, failedShareUploads24h: 0,
            uploadBytesExpectedActive: 0, uploadBytesReceivedActive: 0,
            recentOperationErrors: failed == 0 ? [] : [
                .init(source: "operation", id: "8812", operation: "move", status: "failed", target: "", path: "/2026/Q3/ledger.xlsx",
                      error: "The file is open in another program", occurredAt: now - 3_400),
                .init(source: "operation", id: "8790", operation: "copy", status: "failed", target: "", path: "/2026/Q3/Harbour at dawn, reel 4.mov",
                      error: "No space left on the device", occurredAt: now - 9_900),
            ],
            checkedAt: now)
    }

    private static func activity(_ id: Int64) -> WsModel.VaultActivity {
        let busy: Int64 = id == 5 ? 0 : id == 3 && fails ? 1 : 3
        let recent: [(String, String, Int64)] = [
            ("upload", "/Masters/Harbour at dawn/reel 5.mov", 11), ("upload", "/Masters/Harbour at dawn/reel 4.mov", 14),
            ("move", "/Masters/Harbour at dawn/stills", 52), ("delete", "/Drafts/cut 3.mov", 130), ("upload", "/Sound/gulls.wav", 200),
        ]
        return .init(
            vaultID: id, lastActivityAt: now - (id == 5 ? 41 * 86_400 : 660), lastActivityAction: "upload", uploads24h: busy * 7,
            uploads7d: busy * 46, deletes24h: busy, deletes7d: busy * 9, renames24h: 0, renames7d: busy, moves24h: busy, moves7d: busy * 4,
            copies24h: 0, copies7d: 0, restores24h: 0, restores7d: busy, bytesAdded24h: busy * 7_100_000_000, bytesRemoved24h: busy * 900_000_000,
            topActiveUsers: busy == 0 ? [] : [.init(userID: 14, userName: "studio", count: busy * 7), .init(userID: 11, userName: "cooper", count: busy * 2)],
            topTouchedPaths: [], recentActivity: busy == 0 ? [] : recent.map {
                .init(source: "fs", action: $0.0, path: $0.1, userName: "studio", bytes: 3_400_000, occurredAt: now - $0.2 * 60)
            },
            checkedAt: now)
    }

    private static func security(_ id: Int64) -> WsModel.VaultSecurity {
        let files: Int64 = isNew ? 0 : size(id) / 3_100_000
        return .init(
            vaultID: id, overallStatus: "healthy", encryptionStatus: "encrypted", currentKeyVersion: 2, keyAgeDays: 118,
            trashedKeyVersionsCount: 1, fileCount: files, filesCurrentKeyVersion: files - (id == 3 ? 212 : 0), filesLegacyKeyVersion: id == 3 ? 212 : 0,
            filesUnknownKeyVersion: 0, unauthorizedAccessAttempts24h: 0, rateLimitedAttempts24h: 0, integrityCheckStatus: "not_available",
            checkedAt: now)
    }

    private static func shares(_ id: Int64) -> WsModel.VaultShareStats {
        let links: Int64 = isNew || id == 3 || id == 5 ? 0 : 4
        return .init(
            vaultID: id, activeLinks: links, expiredLinks: 2, revokedLinks: 1, linksCreated24h: 0, linksRevoked24h: 0,
            publicLinks: links / 4, emailValidatedLinks: links / 2, downloads24h: links * 9, uploads24h: 0, deniedAttempts24h: 0,
            rateLimitedAttempts24h: 0, failedAttempts24h: 0,
            topLinksByAccess: links == 0 ? [] : [
                .init(shareID: "a", label: "Lake weekend", rootPath: "/2026/Lake", linkType: "download", accessMode: "public",
                      accessCount: 61, downloadCount: 30, uploadCount: 0, lastAccessedAt: now - 1_800),
                .init(shareID: "b", label: "", rootPath: "/Masters/Harbour at dawn", linkType: "download", accessMode: "email_validated",
                      accessCount: 9, downloadCount: 6, uploadCount: 0, lastAccessedAt: now - 41_000),
            ],
            recentShareEvents: [], checkedAt: now)
    }

    private static func pricing(_ id: Int64) -> WsModel.PriceBudgetDashboardStats {
        .init(activePolicies: isNew ? 0 : 1, blockedSyncs24h: 0, warningNotifications: 0, criticalNotifications: 0, unacknowledgedNotifications: 0,
              pendingOverrides: 0, currentMonthlySpend: isNew ? nil : id == 4 ? "7.41800000" : "1.92000000",
              projectedMonthlySpend: isNew ? nil : id == 4 ? "9.20000000" : nil, currency: "USD", trends: [], activeNotifications: [],
              recentOverrides: [])
    }

    private static func retention(_ id: Int64) -> WsModel.RetentionStats {
        var stats = HealthPreviewData.retention
        (stats.vaultID, stats.scope) = (id, "vault")
        if isNew { (stats.trashedFilesCount, stats.trashedBytesTotal) = (0, 0) }
        return stats
    }

    private static func backup(_ id: Int64) -> WsModel.VaultRecoveryStats {
        let isSet = PreviewData.storage.vaults.contains { $0.vaultID == id && $0.type == "s3" }, bad = id == 3 && fails
        let last = now - (bad ? 31 * 3_600 : 540)
        return .init(vaultID: id, backupPolicyPresent: isSet, backupEnabled: isSet, backupStatus: bad ? "error" : isSet ? "idle" : "unknown",
                     backupIntervalSeconds: isSet ? 900 : 0, lastBackupAt: isNew ? nil : last, lastSuccessAt: isNew ? nil : last,
                     nextExpectedBackupAt: isNew ? nil : last + 900, backupStale: bad, missedBackupCountEstimate: bad ? 123 : 0,
                     retryCount: 0, recoveryReadiness: bad ? "failing" : isSet ? "ready" : "unknown", checkedAt: now)
    }

    private static func trends(_ id: Int64, hours: Int64) -> WsModel.StatsTrends {
        let step: Int64 = hours > 168 ? 4 * 3_600 : hours > 24 ? 3_600 : 600
        let count = Int(hours * 3_600 / step)
        func serie(_ key: String, _ label: String, _ unit: String, _ value: (Double) -> Double) -> WsModel.StatsTrends.Serie {
            .init(key: key, label: label, unit: unit, snapshotType: "vault", points: (0..<count).map {
                .init(createdAt: now - Int64(count - $0) * step, value: value(Double($0) / Double(max(count - 1, 1))))
            })
        }
        let wave = { (t: Double, period: Double) in (sin(t * .pi * 2 * period) + 1) / 2 }
        let size = Double(size(id))
        // Ends at what `sync` says of the last day.
        let moved = Double(sync(id).bytesTotal24h)
        let bad = id == 3 && fails, grown = Double(hours) / 720 * 0.3
        return .init(scope: "vault", vaultID: id, windowHours: hours, series: isNew ? [] : [
            serie("capacity_logical_size", "Logical size", "bytes") { size * (1 - grown * (1 - $0) - 0.004 * wave($0, 9)) },
            serie("capacity_physical_size", "Physical size", "bytes") { size * 1.025 * (1 - grown * (1 - $0)) },
            serie("activity_mutations_24h", "Mutations 24h", "count") { (12 + 60 * wave($0, 3) * wave($0, 11)).rounded() },
            serie("sync_bytes_24h", "Sync bytes 24h", "bytes") { bad && $0 > 0.4 ? 0 : moved * (0.06 + 3.76 * wave($0, 2) * wave($0, 7)) },
            serie("sync_errors_24h", "Sync errors 24h", "count") { bad ? (14 * max(0, ($0 - 0.4) / 0.6)).rounded() : 0 },
            serie("sync_failed_ops_24h", "Failed sync ops 24h", "count") { bad ? (42 * max(0, ($0 - 0.4) / 0.6)).rounded() : 0 },
            serie("retention_trash_bytes", "Trash bytes", "bytes") { 2.3e9 * (0.4 + 0.6 * wave($0, 2)) },
        ], checkedAt: now)
    }
}
#endif
