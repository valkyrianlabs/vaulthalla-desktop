public import Foundation
public import VHContract
import VHCore

/// Something that happened on the server (`health.events.list`): near a time, never said to be the cause of anything.
public struct HealthMoment: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case started, updated, opened, changed, cleared, syncFailed, configured
        /// From a newer server.
        case other
    }

    public var id: String
    public var kind: Kind
    public var date: Date
    public var title: String
    public var detail: String?
    /// What the finding it is about was, or became.
    public var state: HealthState?
    /// The run of a sync that failed, when the server names it (`health.drilldown`).
    public var run: SyncRunReference?
    /// It is about the finding whose timeline this is.
    public var isOwn: Bool

    init(_ event: WsModel.HealthEvent, id: String, isOwn: Bool) {
        self.id = id
        self.isOwn = isOwn
        date = Date(timeIntervalSince1970: TimeInterval(event.at))
        state = event.severity.map(HealthState.init(findingSeverity:))
        let finding = isOwn ? "This finding" : event.title ?? event.class ?? event.message
        switch event.kind {
        case WsModel.HealthEvent.Kind.serverStarted:
            (kind, title) = (.started, "The server started")
        case WsModel.HealthEvent.Kind.versionChanged:
            (kind, title) = (.updated, event.version.map { "The server started with version \($0)" } ?? "The server’s version changed")
            detail = event.previousVersion.map { "Before, it was \($0)." }
        case WsModel.HealthEvent.Kind.findingOpened:
            (kind, title) = (.opened, isOwn ? "This finding opened" : finding)
            detail = isOwn ? nil : "Opened"
        case WsModel.HealthEvent.Kind.findingSeverityChanged:
            (kind, title) = (.changed, isOwn ? "This finding changed" : finding)
            let before = event.previousSeverity.map { HealthState(findingSeverity: $0).word }
            detail = [before.map { "Before: \($0)" }, state.map { "Now: \($0.word)" }].compactMap(\.self).joined(separator: ". ")
        case WsModel.HealthEvent.Kind.findingCleared:
            (kind, title) = (.cleared, isOwn ? "This finding cleared" : finding)
            detail = isOwn ? nil : "Cleared"
        case WsModel.HealthEvent.Kind.syncFailed:
            let vault = event.vaultName ?? event.vaultID.map { "vault \($0)" } ?? "a vault"
            (kind, title) = (.syncFailed, "A sync of \(vault) failed")
            detail = event.error
            if let id = event.vaultID, let run = event.runID { self.run = .init(vaultID: id, vaultName: vault, runID: run) }
        case WsModel.HealthEvent.Kind.configChanged:
            (kind, title) = (.configured, event.message)
        default:
            (kind, title) = (.other, event.message)
        }
    }
}

/// What happened around a finding: from an hour before it opened until it cleared, or until now.
public struct FindingTimeline: Sendable, Hashable {
    /// Syncs of one vault that failed one after another are one line, which stands at the newest and leads to its run.
    public struct Row: Sendable, Hashable, Identifiable {
        public var moment: HealthMoment
        public var times = 1
        /// When the first of them was.
        public var since: Date
        /// Older ones follow that the server didn't send.
        public var isFollowedByGap = false

        public var id: String { moment.id }
        public var title: String {
            guard times > 1, let run = moment.run else { return moment.title }
            return "\(times) syncs of \(run.vaultName) failed"
        }

        init(_ moment: HealthMoment) { (self.moment, since) = (moment, moment.date) }
    }

    /// `moment` is older than all of `rows`.
    static func add(_ moment: HealthMoment, to rows: inout [Row]) {
        if let run = moment.run, let last = rows.last, last.moment.run?.vaultID == run.vaultID, !last.isFollowedByGap {
            rows[rows.count - 1].times += 1
            rows[rows.count - 1].since = moment.date
        } else {
            rows.append(Row(moment))
        }
    }

    /// Every one of them, newest first.
    public var moments: [HealthMoment]
    public var rows: [Row]
    /// Changes of the configuration are kept from this account.
    public var omitsConfiguration: Bool

    public static let before: TimeInterval = 3_600
    static let limit: Int64 = 200
    /// The server answers 90 days at most.
    private static let longest: TimeInterval = 89 * 86_400

    /// What to ask for a finding that opened at `opened`. The same all day long, so the answer is kept under one key.
    public static func request(opened: Date, now: Date = .now) -> Ws.Health.Events.List.Payload {
        let day = ((now.timeIntervalSince1970 - longest) / 86_400).rounded(.down) * 86_400
        let since = max(opened.timeIntervalSince1970 - before, day)
        return .init(since: .value(Int64(since)), limit: .value(limit))
    }

    /// The hour on both sides of the opening: what matters most, and what a long list of newer events pushes out.
    public static func opening(_ opened: Date) -> Ws.Health.Events.List.Payload {
        let at = Int64(opened.timeIntervalSince1970)
        return .init(since: .value(at - Int64(before)), until: .value(at + Int64(before)), limit: .value(limit))
    }

    /// `newest` answers ``request(opened:now:)``, `opening` the other one, asked only when the first was cut short.
    public init(of finding: HealthFindings.Finding, newest: Ws.Health.Events.List.Response,
                opening: Ws.Health.Events.List.Response? = nil) {
        omitsConfiguration = newest.omitted.contains(WsModel.HealthEvent.Kind.configChanged)
        var events = newest.events
        // Where the newest end: the place of a gap.
        var gap: Int?
        if newest.truncated, let oldest = newest.events.last {
            events += (opening?.events ?? []).filter { $0.at <= oldest.at && !newest.events.contains($0) }
            if opening.map({ $0.until < oldest.at }) ?? true { gap = newest.events.count - 1 }
        }
        func isOwn(_ event: WsModel.HealthEvent) -> Bool {
            event.class == finding.findingClass && (event.subject ?? "") == finding.subject
        }
        let opened = finding.why.openedAt.map { Int64($0.timeIntervalSince1970) } ?? 0
        let cleared = events.filter {
            $0.kind == WsModel.HealthEvent.Kind.findingCleared && isOwn($0) && $0.at >= opened
        }.map(\.at).min()
        let gapID = gap.map { Self.key(events[$0]) }

        var seen: [String: Int] = [:]
        moments = []
        rows = []
        for event in events where cleared.map({ event.at <= $0 }) ?? true {
            let key = Self.key(event)
            let count = seen[key, default: 0]
            seen[key] = count + 1
            let moment = HealthMoment(event, id: count == 0 ? key : "\(key)|\(count)", isOwn: isOwn(event))
            moments.append(moment)
            Self.add(moment, to: &rows)
            if key == gapID { rows[rows.count - 1].isFollowedByGap = true }
        }
    }

    static func key(_ event: WsModel.HealthEvent) -> String {
        [event.kind, String(event.at), event.class ?? "", event.subject ?? "", event.runID.map(String.init) ?? event.message]
            .joined(separator: "|")
    }
}

extension NodeQueries {
    /// Whether the node tells what happened around a finding (`health.events.list`). Each call of an account that may read
    /// the audit trail is written there, so ask when somebody looks, and never poll.
    public var tellsHealthEvents: Bool { supports(capability: .healthEvidence) == .yes }

    /// Whether the node pages through a vault's sync runs and names the records a finding is about.
    public var hasHealthDrilldown: Bool { supports(capability: .healthDrilldown) == .yes }
}
