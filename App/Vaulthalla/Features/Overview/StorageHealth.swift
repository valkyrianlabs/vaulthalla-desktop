import AppKit
import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The web console's Health → Storage: each vault's backend, the trash and retention cleanup.
struct StorageHealthPage: View {
    var queries: NodeQueries
    var reading: HealthReading

    var body: some View {
        let storage = queries.query(Ws.Stats.System.Storage.self)
        let retention = queries.query(Ws.Stats.System.Retention.self)
        VStack(alignment: .leading, spacing: Theme.stackSpacing) {
            HealthLead(reading: reading, checks: [.storage] + (hasSyncFinding ? [.sync] : []), figures: [
                .init(label: "Vaults", value: reading.card("system.storage")?.metric("vaults")?.display),
                .init(label: "In the trash", value: reading.card("system.retention")?.metric("trash_bytes")?.display,
                      trendKey: "retention_trash_bytes"),
                .init(label: "Cached files", value: reading.card("system.retention")?.metric("cache_bytes")?.display,
                      trendKey: "retention_cache_bytes"),
            ])
            .padding(.bottom, 8)
            if reading.findings?.findings.contains(where: \.isBucketAhead) == true {
                RestoredServerPanel(console: queries.nodeProtocol?.restoredServerPage).id(HealthAnchor.restoredServer)
            }
            HealthDetailSection(anchor: .storageBackend, title: "Vaults and their storage", reading: reading, query: storage,
                                subject: "storage backends", summary: { Self.describe($0.stats) }) { response in
                StorageBody(stats: response.stats)
            }
            if queries.supports(command: .trashServerGet) != .no { ServerTrashPanel(queries: queries) }
            HealthDetailSection(anchor: .retention, title: "Retention and cleanup", reading: reading,
                                query: retention, subject: "retention", summary: { $0.stats.map(Self.describe) }) { response in
                if let stats = response.stats {
                    RetentionBody(stats: stats)
                } else {
                    Text("The daemon has no retention statistics yet.").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
            }
        }
        .observing(storage, polling: HealthPolling.detail)
        .observing(retention, polling: HealthPolling.detail)
    }

    /// What is wrong with a sync or a bucket is raised by the storage card, and its remedies lead here.
    private var hasSyncFinding: Bool { reading.findings?.findings.contains { $0.check == .sync } == true }

    private static func describe(_ stats: WsModel.StorageBackendStats) -> String {
        "\(Format.count(stats.activeVaultCount)) active, \(Format.count(stats.localVaultCount)) on this server only, "
            + "\(Format.count(stats.s3VaultCount)) with a bucket"
    }

    private static func describe(_ stats: WsModel.RetentionStats) -> String {
        let late = stats.trashedFilesPastRetentionCount + stats.syncEventsPastRetentionCount + stats.auditLogEntriesPastRetentionCount
        return "\(Format.count(stats.trashedFilesCount)) in the trash, "
            + (late == 0 ? "nothing kept too long" : "\(Format.count(late)) kept longer than they should be")
    }
}

// MARK: - A restored server

/// What it means that a bucket holds more than this server knows. What is to happen is decided in the web console, which shows
/// every vault it is about before it asks.
private struct RestoredServerPanel: View {
    var console: URL?

    var body: some View {
        Panel(title: "Was this server restored from a backup?") {
            Text("Some buckets hold newer files than this server knows, written under its own name. "
                + "Nothing is uploaded or deleted there until you say what to do, once for all of them.")
                .foregroundStyle(.fgMuted)
                .frame(maxWidth: Theme.proseWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if let console {
                Button("Decide in Web Console", systemImage: "safari") { NSWorkspace.shared.open(console) }
                    .buttonStyle(.borderedProminent)
                    .help("This question on \(console.host() ?? "the server"), in your browser")
            } else {
                Text("Open the server’s web console, and there Health, then Storage.").foregroundStyle(.fgSubtle)
            }
        }
    }
}

// MARK: - Backends

private struct StorageBody: View {
    var stats: WsModel.StorageBackendStats

    @Environment(AppModel.self) private var model
    @State private var sort: DataSort? = DataSort(column: "name", ascending: true)
    @State private var selection: Int64?

    private static func needsLook(_ vault: WsModel.StorageVaultBackendStats) -> Bool {
        let tone = StatusTone(severity: vault.backendStatus)
        return tone == .warn || tone == .danger || vault.minFreeSpaceOk == false
    }

    var body: some View {
        let focus = model.healthTarget(on: .storageBackend)
        VStack(alignment: .leading, spacing: 16) {
            StatGrid(minimum: 140, uniformHeight: true) {
                StatTile(label: "Vaults", value: Format.count(stats.vaultCountTotal))
                StatTile(label: "Active", value: Format.count(stats.activeVaultCount))
                StatTile(label: "Inactive", value: Format.count(stats.inactiveVaultCount))
                StatTile(label: "Degraded", value: Format.count(stats.degradedVaultCount),
                         tone: stats.degradedVaultCount > 0 ? .warn : nil,
                         highlighted: focus != nil && stats.degradedVaultCount > 0)
                StatTile(label: "In error", value: Format.count(stats.errorVaultCount),
                         tone: stats.errorVaultCount > 0 ? .danger : nil,
                         highlighted: focus != nil && stats.errorVaultCount > 0)
                StatTile(label: "Local / S3", value: "\(stats.localVaultCount) / \(stats.s3VaultCount)")
            }
            DataTable(rows: stats.vaults, id: \.vaultID, columns: Self.columns, sort: $sort, selection: $selection,
                      tone: { vault in
                          let tone = StatusTone(severity: vault.backendStatus)
                          return tone == .warn || tone == .danger ? tone : vault.minFreeSpaceOk == false ? .warn : nil
                      },
                      help: Self.describe, copyText: Self.describe,
                      open: { _ in model.select(.vaults) },
                      empty: "No vaults are configured.")
        }
        .onChange(of: focus?.id, initial: true) {
            guard focus != nil, let first = stats.vaults.first(where: Self.needsLook) else { return }
            sort = DataSort(column: "status", ascending: true)
            selection = first.vaultID
        }
    }

    static func describe(_ vault: WsModel.StorageVaultBackendStats) -> String {
        var lines = ["\(vault.vaultName.isEmpty ? "Vault \(vault.vaultID)" : vault.vaultName) (\(vault.type.uppercased())): \(vault.backendStatus)\(vault.active ? "" : ", inactive")"]
        if let size = vault.vaultSizeBytes { lines.append("stored \(Format.bytes(size))") }
        if let free = vault.freeSpaceBytes {
            lines.append("free \(Format.bytes(free))" + (vault.minFreeSpaceOk == false ? ", below the minimum" : ""))
        }
        if let bucket = vault.bucket { lines.append("\(bucket.contains(",") ? "buckets" : "bucket") \(bucket)") }
        if let total = vault.providerOpsTotal {
            lines.append("provider: \(Format.count(total)) ops, \(Format.count(vault.providerErrorsTotal ?? 0)) errors")
        }
        if let error = vault.lastProviderError, !error.isEmpty { lines.append("last error: \(error)") }
        return lines.joined(separator: "\n")
    }

    @MainActor private static let columns: [DataColumn<WsModel.StorageVaultBackendStats>] = [
        DataColumn("name", "Vault", width: .flexible(min: 140, weight: 1.6), sortKey: { .text($0.vaultName) }) { vault in
            Text(vault.vaultName.isEmpty ? "Vault \(vault.vaultID)" : vault.vaultName)
                .fontWeight(.medium).foregroundStyle(vault.active ? .fg : .fgSubtle)
        },
        DataColumn("type", "Backend", width: .flexible(min: 78, weight: 0.6), sortKey: { .text($0.type) }) { vault in
            Text(vault.type.uppercased()).font(.secondaryText.weight(.medium)).foregroundStyle(.fgMuted)
        },
        DataColumn("status", "Status", width: .flexible(min: 96), sortKey: { vault in
            .number(Double(Severity.rank(Self.severityWord(vault.backendStatus))))
        }) { vault in
            HStack(spacing: 6) {
                StatusSymbol(tone: StatusTone(severity: vault.backendStatus))
                Text(Format.words(vault.backendStatus)).foregroundStyle(.fgMuted)
            }
        },
        DataColumn("active", "Active", width: .flexible(min: 76, weight: 0.7), hideBelow: 760) { vault in
            FactLabel(value: vault.active, yes: "Active", no: "Inactive")
        },
        DataColumn("stored", "Stored", width: .flexible(min: 76), alignment: .trailing,
                   sortKey: { .number($0.vaultSizeBytes.map(Double.init)) }) { vault in
            Text(vault.vaultSizeBytes.map(Format.bytes) ?? "—").monospacedDigit().foregroundStyle(.fg)
        },
        DataColumn("quota", "Quota", width: .flexible(min: 70), alignment: .trailing, hideBelow: 560,
                   sortKey: { .number($0.quotaBytes == 0 ? nil : Double($0.quotaBytes)) }) { vault in
            Text(vault.quotaBytes == 0 ? "none" : Format.bytes(vault.quotaBytes)).monospacedDigit()
                .foregroundStyle(vault.quotaBytes == 0 ? .fgFaint : .fgMuted)
        },
        DataColumn("free", "Free", width: .flexible(min: 84), alignment: .trailing,
                   sortKey: { .number($0.freeSpaceBytes.map(Double.init)) }) { vault in
            HStack(spacing: 4) {
                if vault.minFreeSpaceOk == false {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusTone.warn.color)
                        .help("Below the minimum free space")
                }
                Text(vault.freeSpaceBytes.map(Format.bytes) ?? "—").monospacedDigit().foregroundStyle(.fgMuted)
            }
        },
        DataColumn("bucket", "Bucket", width: .flexible(min: 120, weight: 1.2), hideBelow: 900,
                   sortKey: { .text($0.bucket) }) { vault in
            Text(vault.bucket ?? "—").font(.secondaryText).fontDesign(.monospaced).foregroundStyle(.fgMuted)
                .help(vault.bucket ?? "")
        },
        DataColumn("provider", "Provider errors", width: .flexible(min: 126), alignment: .trailing, hideBelow: 1040,
                   sortKey: { .number($0.providerErrorsTotal.map(Double.init)) }) { vault in
            Text(vault.providerErrorsTotal.map(Format.count) ?? "—").monospacedDigit()
                .foregroundStyle((vault.providerErrorsTotal ?? 0) > 0 ? .fg : .fgFaint)
        },
        DataColumn("encryption", "Upstream encryption", width: .flexible(min: 160), hideBelow: 1180) { vault in
            if vault.type == "s3" {
                FactLabel(value: vault.upstreamEncryptionEnabled, yes: "On", no: "Off")
            } else {
                Text("—").foregroundStyle(.fgFaint)
            }
        },
    ]

    /// Backend statuses ranked like severities, worst first.
    private static func severityWord(_ status: String) -> String {
        switch StatusTone(severity: status) {
        case .danger: "error"
        case .warn: "warning"
        case .unknown: "unknown"
        default: "healthy"
        }
    }
}

// MARK: - Retention

private struct RetentionBody: View {
    var stats: WsModel.RetentionStats

    @Environment(AppModel.self) private var model
    @State private var sort: DataSort?

    private struct Row {
        var key: String
        var label: String
        var kept: String
        var overdue: String
        var overdueCount: Int64
        var policy: String
        var oldest: String
    }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Cleanup").foregroundStyle(.fgSubtle)
                StatusBadge(label: Format.words(stats.cleanupStatus), tone: StatusTone(severity: stats.cleanupStatus))
            }
            .font(.bodyText)
            DataTable(rows: rows, id: \.key, columns: Self.columns, sort: $sort,
                      selection: .constant(nil),
                      tone: { $0.overdueCount > 0 && model.healthTarget(on: .retention) != nil ? .warn : nil },
                      help: { "\($0.label): \($0.kept) kept, \($0.overdue) past retention. Policy: \($0.policy)." })
        }
    }

    @MainActor private static let columns: [DataColumn<Row>] = [
        DataColumn("label", "Data", width: .flexible(min: 110, weight: 1.2)) { row in
            Text(row.label).fontWeight(.medium).foregroundStyle(.fg)
        },
        DataColumn("kept", "Kept", width: .flexible(min: 90), alignment: .trailing) { row in
            Text(row.kept).monospacedDigit().foregroundStyle(.fgMuted)
        },
        DataColumn("overdue", "Past retention", width: .flexible(min: 100), alignment: .trailing,
                   sortKey: { .number(Double($0.overdueCount)) }) { row in
            Text(row.overdue).monospacedDigit().foregroundStyle(row.overdueCount > 0 ? .fg : .fgFaint)
        },
        DataColumn("policy", "Policy", width: .flexible(min: 110, weight: 1.2), hideBelow: 560) { row in
            Text(row.policy).foregroundStyle(.fgMuted)
        },
        DataColumn("oldest", "Oldest", width: .flexible(min: 64), alignment: .trailing, hideBelow: 460) { row in
            Text(row.oldest).monospacedDigit().foregroundStyle(.fgMuted)
        },
    ]

    private var rows: [Row] {
        let days = { (value: Int64) in "\(value) days" }
        let withBytes = { (count: Int64, size: Int64) in "\(Format.count(count)) · \(Format.bytes(size))" }
        let age = { (count: Int64, seconds: Int64?) in
            count == 0 ? "none" : seconds.map { FindingWords.duration($0) } ?? "—"
        }
        return [
            Row(key: "trash", label: "Trash", kept: withBytes(stats.trashedFilesCount, stats.trashedBytesTotal),
                overdue: withBytes(stats.trashedFilesPastRetentionCount, stats.trashedBytesPastRetention),
                overdueCount: stats.trashedFilesPastRetentionCount, policy: days(stats.trashRetentionDays),
                oldest: age(stats.trashedFilesCount, stats.oldestTrashedAgeSeconds)),
            Row(key: "sync", label: "Sync events", kept: Format.count(stats.syncEventsTotal),
                overdue: Format.count(stats.syncEventsPastRetentionCount),
                overdueCount: stats.syncEventsPastRetentionCount,
                policy: days(stats.syncEventRetentionDays)
                    + (stats.syncEventMaxEntries > 0 ? ", max \(Format.count(stats.syncEventMaxEntries))" : ""),
                oldest: "—"),
            Row(key: "audit", label: "Audit log", kept: Format.count(stats.auditLogEntriesTotal),
                overdue: Format.count(stats.auditLogEntriesPastRetentionCount),
                overdueCount: stats.auditLogEntriesPastRetentionCount, policy: days(stats.auditLogRetentionDays),
                oldest: age(stats.auditLogEntriesTotal, stats.oldestAuditLogAgeSeconds)),
            Row(key: "share", label: "Share access events", kept: Format.count(stats.shareAccessEventsTotal),
                overdue: "—", overdueCount: 0, policy: "no separate policy",
                oldest: age(stats.shareAccessEventsTotal, stats.oldestShareAccessEventAgeSeconds)),
            Row(key: "cache", label: "Cache index", kept: withBytes(stats.cacheEntriesTotal, stats.cacheBytesTotal),
                overdue: "\(Format.count(stats.cacheEntriesExpired)) expired · \(Format.count(stats.cacheEvictionCandidates)) to evict",
                overdueCount: stats.cacheEntriesExpired,
                policy: days(stats.cacheExpiryDays)
                    + (stats.cacheMaxSizeBytes > 0 ? ", max \(Format.bytes(stats.cacheMaxSizeBytes))" : ""),
                oldest: "—"),
        ]
    }
}
