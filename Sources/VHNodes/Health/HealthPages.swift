public import Foundation
public import VHContract

/// How many operations and uploads failed in a day, in one sentence wherever it is said. The server's list of recent errors isn't
/// that: it has cancelled ones and old ones too, so its length is never given as a number of failures.
public enum FailedOperations {
    public static func sentence(_ failed: Int64) -> String {
        failed == 0 ? "Nothing failed in 24 hours" : "\(failed.formatted()) failed in 24 hours"
    }

    /// `counted`: what the server's overview says, which the page leads with; the queue's own count stands in for it where the
    /// overview has none. The queue only adds when the last one was, and what was cancelled.
    public static func summary(counted: Int64?, _ stats: WsModel.OperationStats, ago: (Int64) -> String) -> String {
        let failed = counted ?? stats.failedOperations24h + stats.failedShareUploads24h
        var parts = [sentence(failed)]
        if failed > 0, let last = lastFailure(stats) { parts.append("the last \(ago(last))") }
        if stats.cancelledOperations24h > 0 { parts.append("\(stats.cancelledOperations24h.formatted()) cancelled") }
        return parts.joined(separator: ", ")
    }

    /// The newest one that failed and wasn't just cancelled, within the day.
    static func lastFailure(_ stats: WsModel.OperationStats) -> Int64? {
        stats.recentOperationErrors.filter { ["error", "failed"].contains($0.status.lowercased()) }.compactMap(\.occurredAt).max()
            .flatMap { $0 > stats.checkedAt - 86_400 ? $0 : nil }
    }
}

/// What the header of a health page says about the page's own checks, and about nothing else of the server.
public struct HealthPageMark: Sendable, Hashable {
    /// What nobody has acknowledged or silenced, worst first.
    public var attention: [HealthFindings.Finding]
    /// How the page's check is; nil while it isn't known, and for one that is only measured.
    public var state: HealthState?

    public var errors: Int { attention.filter { $0.healthState == .critical }.count }
    public var warnings: Int { attention.count - errors }

    /// `check`: the page's own. `also`: checks whose findings the server sends to this page; their state is no matter of it.
    public init(_ check: HealthCheck, also: [HealthCheck] = [], rows: [HealthCheckRow], findings: [HealthFindings.Finding]) {
        let own = findings.filter { finding in finding.check.map { $0 == check || also.contains($0) } ?? false }
        attention = own.enumerated().filter { $0.element.state == .active && !$0.element.isUnchecked }
            .sorted { ($0.element.healthState.order, $0.offset) < ($1.element.healthState.order, $1.offset) }.map(\.element)
        let others = own.filter { $0.check != check && !$0.isUnchecked }.map(\.healthState)
        let state = rows.first { $0.check == check }.flatMap { HealthState.worst([$0.state] + others) }
        self.state = check == .database && state != .critical && state != .warning ? nil : state
    }
}

extension HealthFindings.Finding {
    /// A bucket holds newer files than this server knows: the server was restored from an older backup, or a copy of it runs.
    public var isBucketAhead: Bool { findingClass == "system.storage.bucket_ahead" }
}

extension NodeProtocol {
    /// Where somebody says what is to happen with the buckets of a restored server. Only the web console asks that.
    public var restoredServerPage: URL? { consolePage("/health/storage#restored-server") }
}
