public import Foundation
public import VHContract

/// What happened to the server while the trends were recorded: it started, its version or its settings changed, a sync
/// failed (`health.events.list`). Near in time to what the lines do, never said to be why.
public struct TrendEvents: Sendable, Hashable {
    /// Every one of them in the window, newest first.
    public var moments: [HealthMoment]
    /// For a list: syncs of one vault that failed one after another are one line.
    public var rows: [FindingTimeline.Row]
    /// Changes of the settings are kept from this account.
    public var omitsConfiguration: Bool
    /// The server had more than it sends: what came before this isn't here.
    public var startsAt: Date?

    /// The findings have their own pages, so what opened and cleared stays out.
    private static let kinds: Set<String> = [
        WsModel.HealthEvent.Kind.serverStarted, WsModel.HealthEvent.Kind.versionChanged, WsModel.HealthEvent.Kind.configChanged,
        WsModel.HealthEvent.Kind.syncFailed,
    ]

    /// What to ask for the last `hours`, by somebody who looked at `asked`. The same for the whole hour: each answer is written to
    /// the audit trail of an account that may read it, so opening the page again doesn't ask again.
    public static func request(hours: Int64, asked: Date) -> Ws.Health.Events.List.Payload {
        let hour = Int64((asked.timeIntervalSince1970 / 3_600).rounded(.down)) * 3_600
        return .init(since: .value(hour - hours * 3_600), limit: .value(FindingTimeline.limit))
    }

    public init(_ answer: Ws.Health.Events.List.Response, in window: ClosedRange<Date>) {
        omitsConfiguration = answer.omitted.contains(WsModel.HealthEvent.Kind.configChanged)
        startsAt = answer.truncated ? answer.events.map(\.at).min().map { Date(timeIntervalSince1970: TimeInterval($0)) } : nil
        var seen: [String: Int] = [:]
        moments = answer.events.filter { Self.kinds.contains($0.kind) }.sorted { $0.at > $1.at }.compactMap { event in
            let key = FindingTimeline.key(event)
            let count = seen[key, default: 0]
            seen[key] = count + 1
            let moment = HealthMoment(event, id: count == 0 ? key : "\(key)|\(count)", isOwn: false)
            // One that came after the last sample still belongs to the end of the chart.
            return moment.date >= window.lowerBound ? moment : nil
        }
        rows = moments.reduce(into: []) { FindingTimeline.add($1, to: &$0) }
    }

    /// The one that stands where somebody points, as far as a hundredth of the window away, or `around` where that is more.
    public static func moment(at date: Date, of moments: [HealthMoment], in window: ClosedRange<Date>, around: TimeInterval = 0) -> HealthMoment? {
        let reach = max(window.upperBound.timeIntervalSince(window.lowerBound) / 100, around)
        return moments.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { abs($0.date.timeIntervalSince(date)) <= reach ? $0 : nil }
    }
}
