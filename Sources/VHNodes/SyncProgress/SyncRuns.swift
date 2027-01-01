public import Foundation
public import VHContract
import VHCore

/// One recorded sync run of a vault, as something else names it.
public struct SyncRunReference: Sendable, Hashable {
    public var vaultID: Int64
    public var vaultName: String
    public var runID: Int64

    public init(vaultID: Int64, vaultName: String, runID: Int64) {
        self.vaultID = vaultID
        self.vaultName = vaultName
        self.runID = runID
    }
}

/// What a run came to. `silent` is this client's reading of a run that never ended: the server most likely stopped in the
/// middle of it, and nothing will ever end its row.
public enum SyncRunState: String, Sendable, Hashable, CaseIterable {
    case success, error, stalled, cancelled, running, pending, silent
    /// From a newer server.
    case unknown

    public var word: String {
        switch self {
        case .success: "Success"
        case .error: "Failed"
        case .stalled: "Stalled"
        case .cancelled: "Cancelled"
        case .running: "Running"
        case .pending: "Pending"
        case .silent: "No sign of life"
        case .unknown: "Unknown"
        }
    }
}

/// What a recorded run reads as. The times are the server's; `clock` knows how far it is from this Mac's.
extension WsModel.SyncRun {
    /// A transfer gives a sign of life every half minute, a listing less often: after this long without one it isn't running.
    public static let silentAfter: TimeInterval = 300

    private var lastSign: Int64 { max(heartbeatAt ?? 0, startedAt) }

    public func state(clock: ServerClock = .init(), now: Date = .now) -> SyncRunState {
        let told = SyncRunState(rawValue: status) ?? .unknown
        guard told == .running || told == .pending, endedAt == nil,
              now.timeIntervalSince(lastSign(clock)) > Self.silentAfter else { return told }
        return .silent
    }

    /// When it last said anything.
    public func lastSign(_ clock: ServerClock = .init()) -> Date { clock.date(lastSign) }

    public func started(_ clock: ServerClock = .init()) -> Date { clock.date(startedAt) }

    /// "42 s", "for 5 min so far", "no sign of life since 1:05 PM"
    public func lengthText(clock: ServerClock = .init(), now: Date = .now, calendar: Calendar = .current,
                           locale: Locale = .current) -> String? {
        switch state(clock: clock, now: now) {
        case .silent:
            return "no sign of life since \(FindingWords.moment(lastSign(clock), now: now, calendar: calendar, locale: locale))"
        case .running:
            return "for \(FindingWords.duration(Int64(max(0, now.timeIntervalSince(started(clock)))))) so far"
        default:
            return durationSeconds.map { $0 < 1 ? "less than a second" : FindingWords.duration($0) }
        }
    }

    /// "12 operations, 1.2 GB sent, 3 failed"
    public func amountText(locale: Locale = .current) -> String {
        func count(_ number: Int64, _ one: String) -> String {
            "\(number.formatted(.number.locale(locale))) \(number == 1 ? one : one + "s")"
        }
        return [numOpsTotal > 0 ? count(numOpsTotal, "operation") : "no operations",
                bytesUp > 0 ? "\(ByteSize.text(bytesUp, locale: locale)) sent" : nil,
                bytesDown > 0 ? "\(ByteSize.text(bytesDown, locale: locale)) received" : nil,
                numFailedOps > 0 ? "\(numFailedOps.formatted(.number.locale(locale))) failed" : nil,
                numConflicts > 0 ? count(numConflicts, "conflict") : nil].compactMap(\.self).joined(separator: ", ")
    }

    /// Why it ended as it did, in the server's words.
    public var reason: String? { [errorMessage, stallReason, errorCode].compactMap(\.self).first { !$0.isEmpty } }

    /// "by the schedule", "as retry 2". Servers before 1.46.0 wrote `webhook` for every run outside the schedule, a person's
    /// included, and such runs stay on record for weeks after an update: what it says is true of both, and the console's words.
    public var triggerText: String {
        if retryAttempt > 0 { return "as retry \(retryAttempt)" }
        return switch trigger {
        case Trigger.schedule: "by the schedule"
        case Trigger.manual: "by hand"
        case Trigger.startup: "when the server started"
        case Trigger.webhook: "outside the schedule"
        case Trigger.retry: "as a retry"
        default: trigger
        }
    }

    /// All of it in a line: what a mark is called for somebody who can't see it.
    public func label(clock: ServerClock = .init(), now: Date = .now, calendar: Calendar = .current, locale: Locale = .current)
        -> String {
        [state(clock: clock, now: now).word, FindingWords.moment(started(clock), now: now, calendar: calendar, locale: locale),
         lengthText(clock: clock, now: now, calendar: calendar, locale: locale), amountText(locale: locale), reason]
            .compactMap(\.self).joined(separator: ", ")
    }
}

/// The runs on hand: the newest page, read again and again, and the older ones somebody asked for. They stay one list while
/// new runs push the pages along.
public struct SyncRunHistory: Sendable, Hashable {
    /// Newest first.
    public private(set) var runs: [WsModel.SyncRun] = []
    /// Where the older ones begin; nil: there are none.
    public private(set) var nextBefore: Int64?

    public static let page: Int64 = 30

    public init() {}

    public static func request(vault: Int64, before: Int64? = nil) -> Ws.Stats.Vault.Sync.Runs.Payload {
        .init(vaultID: vault, limit: .value(page), beforeID: before.map { .value($0) })
    }

    /// One run by itself.
    public static func request(_ run: SyncRunReference) -> Ws.Stats.Vault.Sync.Runs.Payload {
        .init(vaultID: run.vaultID, limit: .value(1), beforeID: .value(run.runID + 1))
    }

    public mutating func take(newest page: WsModel.VaultSyncRuns) {
        let known = Set(runs.map(\.id))
        // Without a run in common there may be others in between: start anew.
        guard page.nextBefore != nil, page.runs.contains(where: { known.contains($0.id) }) else {
            (runs, nextBefore) = (page.runs, page.nextBefore)
            return
        }
        let fresh = Set(page.runs.map(\.id))
        runs = page.runs + runs.filter { !fresh.contains($0.id) }
    }

    public mutating func take(older page: WsModel.VaultSyncRuns) {
        let known = Set(runs.map(\.id))
        runs += page.runs.filter { !known.contains($0.id) }
        nextBefore = page.nextBefore
    }
}
