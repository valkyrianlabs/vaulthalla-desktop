import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The web console's Health → Database: what PostgreSQL holds and how busy it is. Its figures are shown and never judged; what
/// stops Vaulthalla (no connection left, a transaction that stays open, deadlocks) the server raises as a finding, and that
/// stands here as on any page.
struct DatabaseHealthPage: View {
    var queries: NodeQueries
    var reading: HealthReading

    @State private var showsTables = false
    @State private var showsPool = false

    private static let charts: Set<String> = ["db_connections_total", "db_size_bytes", "db_cache_hit_ratio", "db_oldest_transaction_age_seconds"]

    var body: some View {
        let db = queries.query(Ws.Stats.System.Db.self)
        let health = queries.query(Ws.Stats.System.Health.self)
        let card = reading.card("system.db")
        VStack(alignment: .leading, spacing: Theme.stackSpacing) {
            HealthLead(reading: reading, checks: [.database], figures: [
                .init(label: "Connections in use", value: card?.metric("connections")?.display, trendKey: "db_connections_total"),
                .init(label: "Oldest open transaction", value: card?.metric("oldest_tx").flatMap { $0.numericValue == 0 ? "None" : $0.display }, trendKey: "db_oldest_transaction_age_seconds"),
                .init(label: "Size", value: card?.metric("size")?.display, trendKey: "db_size_bytes"),
                .init(label: "Reads from cache", value: card?.metric("cache_hit")?.display, trendKey: "db_cache_hit_ratio"),
            ])
            .padding(.bottom, 8)
            HealthDetailSection(anchor: .database, title: "Every reading", reading: reading, query: db, subject: "database statistics",
                                showsState: false, summary: { $0.stats.map(Self.describe) }) { response in
                if let stats = response.stats {
                    DatabaseReadings(stats: stats)
                } else {
                    Text("The server has no database statistics yet.").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
            }
            if let tables = db.value?.stats?.largestTables {
                NamedDisclosure(title: "Largest tables", summary: tables.first.map { "\(Self.name($0)) is the largest, \(Format.bytes($0.totalBytes))" },
                                isOpen: $showsTables) {
                    BarList(items: tables.map { table in
                        BarItem(id: table.tableName, label: Self.name(table), detail: "~\(Format.count(table.rowEstimate)) rows",
                                value: Double(table.totalBytes), display: Format.bytes(table.totalBytes),
                                help: "\(table.tableName): table \(Format.bytes(table.tableBytes)), indexes \(Format.bytes(table.indexBytes))",
                                monospaced: true)
                    }, empty: "No table sizes reported.")
                }
            }
            if let pool = health.value?.stats.database {
                NamedDisclosure(title: "Vaulthalla’s connection pool", summary: "\(Format.count(pool.inUse)) of \(Format.count(pool.poolSize)) in use",
                                isOpen: $showsPool) {
                    ConnectionPoolReadings(pool: pool)
                }
            }
            ServerTrendsSection(queries: queries, reading: reading, only: Self.charts)
        }
        .observing(db, polling: HealthPolling.detail)
        .observing(health, polling: HealthPolling.detail)
    }

    private static func name(_ table: WsModel.DbStats.LargestTable) -> String { table.tableName.replacingOccurrences(of: "public.", with: "") }

    private static func describe(_ stats: WsModel.DbStats) -> String {
        guard stats.connected else { return "Not connected" }
        return "\(Format.bytes(stats.dbSizeBytes)), \(Format.count(stats.connectionsTotal))"
            + (stats.connectionsMax.map { " of \(Format.count($0))" } ?? "") + " connections"
            + (stats.cacheHitRatio.map { ", \(Format.percent($0, digits: 1)) of reads from cache" } ?? "")
    }
}

private struct DatabaseReadings: View {
    var stats: WsModel.DbStats

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = stats.error, !error.isEmpty {
                Text(error).fontDesign(.monospaced).foregroundStyle(.fgMuted).textSelection(.enabled)
            }
            StatGrid(minimum: 172, uniformHeight: true) {
                StatTile(label: "Connected", value: stats.connected ? "Yes" : "No", hint: stats.databaseName)
                StatTile(label: "Connections", value: "\(stats.connectionsTotal) / \(stats.connectionsMax.map(String.init) ?? "—")",
                         hint: stats.connectionsMax == nil ? "limit not reported" : "in use / allowed")
                StatTile(label: "Busy / idle", value: "\(stats.connectionsActive) / \(stats.connectionsIdle)")
                StatTile(label: "Idle in a transaction", value: Format.count(stats.connectionsIdleInTransaction))
                StatTile(label: "Oldest transaction", value: stats.oldestTransactionAgeSeconds.map { $0 > 0 ? FindingWords.duration($0) : "None" })
                StatTile(label: "Size", value: Format.bytes(stats.dbSizeBytes))
                StatTile(label: "Reads from cache", value: stats.cacheHitRatio.map { Format.percent($0) },
                         hint: "Depends on what is read")
                // An older server only has the totals since the statistics were reset.
                StatTile(label: "Deadlocks", value: Format.count(stats.deadlocks24h ?? stats.deadlocks), hint: since(stats.deadlocks24h))
                StatTile(label: "Temporary files", value: Format.bytes(stats.tempBytes24h ?? stats.tempBytes), hint: since(stats.tempBytes24h))
                StatTile(label: "Slow queries", value: stats.slowQueryCount.map(Format.count),
                         hint: stats.pgStatStatementsEnabled ? "on record" : "needs pg_stat_statements")
            }
        }
    }

    private func since(_ day: Int64?) -> String { day == nil ? "since its statistics were reset" : "in 24 hours" }
}

/// The connections Vaulthalla keeps open for itself.
private struct ConnectionPoolReadings: View {
    var pool: WsModel.SystemHealth.Database

    var body: some View {
        StatGrid(minimum: 172, uniformHeight: true) {
            StatTile(label: "Database answers", value: pool.reachable ? "Yes" : "No", hint: pool.reachable ? "in \(pool.probeLatencyMs) ms" : nil)
            StatTile(label: "In use", value: Format.count(pool.inUse))
            StatTile(label: "Idle", value: Format.count(pool.idle))
            StatTile(label: "Broken", value: Format.count(pool.brokenIdle))
            StatTile(label: "Waited in vain", value: Format.count(pool.acquireTimeouts), hint: "since the server started")
            StatTile(label: "Reconnected", value: Format.count(pool.reconnects),
                     hint: pool.reconnectFailures > 0 ? "\(Format.count(pool.reconnectFailures)) failed" : "since the server started")
        }
    }
}
