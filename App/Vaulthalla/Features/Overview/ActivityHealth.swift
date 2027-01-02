import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The web console's Health → Activity: the operation queue with recent failures, then trends from the stats
/// snapshots, charted by unit with a value readout under the pointer.
struct ActivityHealthPage: View {
    var queries: NodeQueries
    var reading: HealthReading

    var body: some View {
        let operations = queries.query(Ws.Stats.System.Operations.self)
        VStack(alignment: .leading, spacing: Theme.stackSpacing) {
            HealthLead(reading: reading, checks: [.operations], figures: [
                .init(label: "Running", value: reading.card("system.operations")?.metric("in_progress")?.display,
                      trendKey: "operations_in_progress"),
                .init(label: "Waiting", value: reading.card("system.operations")?.metric("pending")?.display,
                      trendKey: "operations_pending"),
                .init(label: "Failed in 24 hours", value: reading.card("system.operations")?.metric("failed_24h")?.display,
                      trendKey: "operations_failed_24h"),
                .init(label: "Stuck", value: reading.card("system.operations")?.metric("stalled")?.display,
                      trendKey: "operations_stalled"),
            ])
            .padding(.bottom, 8)
            HealthDetailSection(anchor: .operationQueue, title: "Queue and recent failures", reading: reading,
                                query: operations, subject: "operations", summary: { $0.stats.map(describe) }) { response in
                if let stats = response.stats {
                    OperationsBody(stats: stats, reading: reading)
                } else {
                    Text("The daemon has no operation statistics yet.").font(.secondaryText).foregroundStyle(.fgSubtle)
                }
            }
            ServerTrendsSection(queries: queries, reading: reading)
        }
        .observing(operations, polling: HealthPolling.detail)
    }

    /// The number is the one the page leads with.
    private func describe(_ stats: WsModel.OperationStats) -> String {
        FailedOperations.summary(counted: reading.card("system.operations")?.metric("failed_24h")?.numericValue.flatMap { Int64(exactly: $0.rounded()) },
                                 stats) { Format.relative(epoch: $0) }
    }
}

// MARK: - Operations

private struct OperationsBody: View {
    var stats: WsModel.OperationStats
    var reading: HealthReading

    @Environment(AppModel.self) private var model
    @Environment(\.failuresShown) private var failuresShown
    @State private var sort: DataSort? = DataSort(column: "when", ascending: false)
    @State private var selection: String?

    var body: some View {
        let focus = model.healthTarget(on: .operationQueue)
        let rows = Array(stats.recentOperationErrors.enumerated()).map { FailureRow(index: $0, error: $1) }
        let tone = StatusTone(severity: stats.overallStatus)
        VStack(alignment: .leading, spacing: 20) {
            StatGrid(minimum: 180, uniformHeight: true) {
                StatTile(label: "Queued", value: Format.count(stats.pendingOperations),
                         hint: stats.oldestPendingOperationAgeSeconds.map { "oldest \(FindingWords.duration($0))" })
                StatTile(label: "In progress", value: Format.count(stats.inProgressOperations),
                         hint: stats.oldestInProgressOperationAgeSeconds.map { "oldest \(FindingWords.duration($0))" })
                StatTile(label: "Stalled", value: Format.count(stats.stalledOperations),
                         hint: "no progress for \(FindingWords.duration(stats.staleThresholdSeconds))",
                         tone: stats.stalledOperations > 0 && (tone == .warn || tone == .danger) ? tone : nil,
                         highlighted: focus?.metricKey == "stalled" || focus?.code == "system.operations.stalled")
                StatTile(label: "Failed (24 h)", value: Format.count(stats.failedOperations24h),
                         tone: stats.failedOperations24h > 0 && (tone == .warn || tone == .danger) ? tone : nil,
                         highlighted: focus?.code == "system.operations.failed_recent")
                StatTile(label: "Cancelled (24 h)", value: Format.count(stats.cancelledOperations24h))
                StatTile(label: "Share uploads", value: Format.count(stats.activeShareUploads),
                         hint: "\(Format.count(stats.stalledShareUploads)) stalled · "
                            + "\(Format.count(stats.failedShareUploads24h)) failed (24 h)")
            }

            AdaptiveColumns(minColumnWidth: 220, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    SubHeading("By status")
                    BarList(items: Self.bars(stats.operationsByStatus), empty: "No operations recorded.")
                }
                VStack(alignment: .leading, spacing: 8) {
                    SubHeading("By type")
                    BarList(items: Self.bars(stats.operationsByType), empty: "No operations recorded.")
                }
                VStack(alignment: .leading, spacing: 8) {
                    SubHeading("Active share uploads")
                    if stats.uploadBytesExpectedActive > 0 {
                        ProgressView(value: Double(stats.uploadBytesReceivedActive),
                                     total: Double(stats.uploadBytesExpectedActive))
                            .tint(.accentFill)
                        Text("\(Format.bytes(stats.uploadBytesReceivedActive)) of "
                             + "\(Format.bytes(stats.uploadBytesExpectedActive))"
                             + (stats.oldestActiveUploadAgeSeconds.map { " · oldest \(FindingWords.duration($0))" } ?? ""))
                            .font(.secondaryText).monospacedDigit().foregroundStyle(.fgMuted)
                    } else {
                        Text(stats.activeShareUploads == 0 ? "No share uploads in flight." : "Upload progress isn't reported.")
                            .font(.secondaryText).foregroundStyle(.fgSubtle)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SubHeading("Latest failed and cancelled")
                if let operation = focus?.operation {
                    OpenedFailure(operation: operation, rows: rows, reading: reading)
                        #if DEBUG
                        // For tools/ui/sweep.sh: whether the page really went there.
                        .onScrollVisibilityChange(threshold: 0.9) { print("VHDebugShown failure=\($0)") }
                        #endif
                }
                DataTable(rows: rows, id: \.id, columns: Self.columns, sort: $sort, selection: $selection,
                          tone: { StatusTone(severity: $0.error.status) == .danger ? .danger : nil },
                          help: \.description, copyText: \.description,
                          empty: "No failed or cancelled operations on record.")
            }
            .id(FailuresAnchor.failures)
        }
        // Led here from a finding: that operation is the selected one, and in view.
        .task(id: focus?.id) {
            guard let operation = focus?.operation else { return }
            selection = FailureRow.id(operation)
            failuresShown.wrappedValue = focus?.id
        }
    }

    private static func bars(_ counts: [String: Int64]) -> [BarItem] {
        counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map { key, value in
            BarItem(id: key, label: Format.words(key), value: Double(value), display: Format.count(value))
        }
    }

    @MainActor private static let columns: [DataColumn<FailureRow>] = [
        DataColumn("when", "When", width: .flexible(min: 90, weight: 0.8),
                   sortKey: { .number($0.error.occurredAt.map(Double.init)) }) { row in
            Text(row.error.occurredAt.map { Format.relative(epoch: $0) } ?? "—")
                .monospacedDigit().foregroundStyle(.fgSubtle)
        },
        DataColumn("op", "Operation", width: .flexible(min: 90, weight: 0.8), sortKey: { .text($0.error.operation) }) { row in
            Text(Format.words(row.error.operation)).foregroundStyle(.fg)
        },
        DataColumn("status", "Status", width: .flexible(min: 90, weight: 0.7), sortKey: { .text($0.error.status) }) { row in
            HStack(spacing: 6) {
                StatusSymbol(tone: StatusTone(severity: row.error.status))
                Text(Format.words(row.error.status)).foregroundStyle(.fgMuted)
            }
        },
        DataColumn("path", "Path", width: .flexible(min: 160, weight: 1.6), hideBelow: 620,
                   sortKey: { .text($0.error.path.isEmpty ? $0.error.target : $0.error.path) }) { row in
            // AnyView: `truncationMode`'s opaque result can't cross into the column's main-actor cell otherwise.
            AnyView(Text(row.error.path.isEmpty ? (row.error.target.isEmpty ? "—" : row.error.target) : row.error.path)
                .fontDesign(.monospaced).font(.secondaryText).truncationMode(.middle).foregroundStyle(.fgMuted))
        },
        DataColumn("error", "Error", width: .flexible(min: 140, weight: 1.6), hideBelow: 480) { row in
            Text(row.error.error ?? "—").foregroundStyle(.fgMuted)
        },
    ]
}

/// Where a failed operation a finding leads to is shown.
enum FailuresAnchor { case failures }

extension EnvironmentValues {
    /// The link whose failed operation the page shows, for the page to scroll there.
    @Entry var failuresShown: Binding<UUID?> = .constant(nil)
}

private struct FailureRow: Identifiable {
    var index: Int
    var error: WsModel.OperationStats.RecentOperationError

    /// An older server doesn't say which row it is.
    var id: String { error.id.map { Self.id(OperationReference(source: error.source, id: $0)) } ?? "#\(index)" }

    static func id(_ operation: OperationReference) -> String { "\(operation.source)|\(operation.id)" }

    var description: String {
        var parts = ["\(Format.words(error.operation)) \(error.status)"]
        if let at = error.occurredAt {
            parts.append(Date(timeIntervalSince1970: TimeInterval(at)).formatted(date: .abbreviated, time: .standard))
        }
        if !error.path.isEmpty { parts.append(error.path) } else if !error.target.isEmpty { parts.append(error.target) }
        if let message = error.error { parts.append(message) }
        return parts.joined(separator: "\n")
    }
}

/// The failure a finding led to, whole. The finding counts a day and the list has only the latest, so it may not be among
/// them: then there is what the finding itself says.
private struct OpenedFailure: View {
    var operation: OperationReference
    var rows: [FailureRow]
    var reading: HealthReading

    var body: some View {
        let listed = rows.first { $0.id == FailureRow.id(operation) }?.error
        let subject = reading.findings?.findings.lazy.flatMap(\.why.subjects).first { $0.operation == operation }
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StatusSymbol(tone: StatusTone(severity: listed?.status ?? "failed"))
                Text(Format.words(listed?.operation ?? subject?.name ?? "Operation")).fontWeight(.medium).foregroundStyle(.fg)
                Text(Format.words(listed?.status ?? "failed")).foregroundStyle(.fgMuted)
                Spacer(minLength: 0)
                if let at = listed?.occurredAt.map({ Date(timeIntervalSince1970: TimeInterval($0)) }) ?? subject?.at {
                    Text(FindingWords.moment(at)).foregroundStyle(.fgSubtle).monospacedDigit()
                }
            }
            if let place = listed.map({ $0.path.isEmpty ? $0.target : $0.path }), !place.isEmpty {
                Text(place).font(.secondaryCode).foregroundStyle(.fgMuted)
            }
            if let error = listed?.error ?? subject?.detail { Text(error).foregroundStyle(.fg) }
            if listed == nil {
                Text(subject == nil ? "The failure you opened is no longer among the latest ones."
                    : "The failure you opened is older than the list below, so its path isn’t shown.")
                    .foregroundStyle(.fgSubtle)
            }
        }
        .font(.secondaryText)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.selection, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
    }
}
