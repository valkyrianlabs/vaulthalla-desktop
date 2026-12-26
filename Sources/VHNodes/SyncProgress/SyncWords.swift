public import Foundation
public import VHContract

// Live sync progress and parity (the server's design/sync/progress.md; the web console's features/vaults/progress/model.ts
// is the reference): what a running round, a file on its way, a time left and a copy read as. Pure: every number is the
// server's, and one it left out stays unknown.

public typealias SyncRound = WsModel.SyncPass
public typealias SyncRemote = WsModel.SyncRemoteProgress
public typealias SyncMovingFile = WsModel.SyncFile
public typealias SyncCopy = WsModel.SyncRemoteParity

/// Numbers and lengths of time the sync texts share.
public enum SyncText {
    public static func size(_ bytes: Int64) -> String { BucketText.size(bytes) }

    /// "14 MB/s", "8.7 MB/s": a speed that keeps moving needs no more digits than that.
    public static func speed(_ bytesPerSecond: Int64) -> String {
        let units: [(Double, String)] = [(1e9, "GB/s"), (1e6, "MB/s"), (1e3, "KB/s")]
        let value = Double(bytesPerSecond)
        for (size, unit) in units where value >= size {
            let scaled = value / size
            return "\(scaled.formatted(.number.precision(.fractionLength(scaled < 9.95 ? 1 : 0)))) \(unit)"
        }
        return "\(bytesPerSecond.formatted()) B/s"
    }

    /// A length of time as one would say it: no more precise than it can be known.
    public static func roughly(_ seconds: Int64) -> String {
        if seconds < 60 { return "less than a minute" }
        let minutes = Int64((Double(seconds) / 60).rounded())
        if minutes < 10 { return "\(minutes) min" }
        let fives = Int64((Double(minutes) / 5).rounded()) * 5
        if fives < 60 { return "\(fives) min" }
        let tens = Int64((Double(minutes) / 10).rounded()) * 10
        if tens < 600 { return "\(tens / 60) h" + (tens % 60 == 0 ? "" : " \(tens % 60) min") }
        let hours = Int64((Double(minutes) / 60).rounded())
        return hours < 48 ? "\(hours) h" : "\(Int64((Double(hours) / 24).rounded())) days"
    }

    /// "in 6 s", "in 5 min".
    static func soon(_ seconds: Int64) -> String { seconds < 90 ? "in \(max(1, seconds)) s" : "in \(roughly(seconds))" }

    /// The provider and storage class people know a copy by: "AWS, Glacier Deep Archive".
    public static func copyTitle(name: String, provider: String?, tier: String?) -> String {
        let who = provider ?? name
        guard let tier, !tier.isEmpty else { return who }
        return "\(who), \(BucketTier.title(tier, provider: provider))"
    }
}

/// The server's clock against this Mac's: every time in an answer is the server's.
public struct ServerClock: Hashable, Sendable {
    /// Seconds the server is ahead.
    public var ahead: Double

    public init(ahead: Double = 0) { self.ahead = ahead }

    public init(serverNow: Int64, received: Date) { ahead = Double(serverNow) - received.timeIntervalSince1970 }

    public func seconds(until epoch: Int64, now: Date) -> Int64 {
        max(0, Int64((Double(epoch) - ahead - now.timeIntervalSince1970).rounded()))
    }

    public func date(_ epoch: Int64) -> Date { Date(timeIntervalSince1970: Double(epoch) - ahead) }
}

private func share(_ part: Int64, of whole: Int64) -> Double {
    whole > 0 ? min(1, max(0, Double(part) / Double(whole))) : 0
}

// MARK: - The sign

/// What the menu bar icon and the sidebar's Sync row carry while there is something to know. Each has its own shape, so
/// neither is told by colour alone. A round that only compares has none: it comes every few minutes.
public enum SyncSign: Hashable, Sendable {
    /// Files (or deletions) are on their way.
    case moving
    /// A file failed and waits for the next round, or a running round is stuck.
    case trouble

    /// Of several: what needs a look comes first.
    public static func of(_ signs: some Sequence<SyncSign>) -> SyncSign? {
        signs.reduce(nil) { $0 == .trouble ? $0 : $1 }
    }

    public var text: String {
        switch self {
        case .moving: "Syncing"
        case .trouble: "A sync needs a look"
        }
    }
}

// MARK: - A round

extension WsModel.SyncPass {
    public var isRunning: Bool { status == Status.running }

    /// Worth a card of its own: it has something to move or to delete. A round that only compares passes in silence.
    public var hasWork: Bool { total.files + removals > 0 }

    /// 0…1 of what it moves, by bytes (by files when all of them are empty). 1 is only for a round that is over.
    public var fraction: Double {
        let at = total.bytes > 0 ? share(bytesMoved, of: total.bytes)
            : total.files > 0 ? share(done.files, of: total.files) : share(removalsDone, of: removals)
        return isRunning ? min(at, 0.999) : at
    }

    /// The bar's first part: files that are complete. The rest up to ``fraction`` moved of the files in flight.
    public var doneFraction: Double { total.bytes > 0 ? min(share(done.bytes, of: total.bytes), fraction) : fraction }

    /// "62%": rounded down, so 100 is said once it is true.
    public var percentText: String { "\(Int(fraction * 100))%" }

    /// Files are on their way for more than a minute and nothing of them arrived in the last half: a connection that is
    /// gone, or a provider that doesn't answer. A dropped part that is sent again in time isn't that.
    public func isStuck(clock: ServerClock, now: Date) -> Bool {
        isRunning && bytesPerSecond == nil && !active.isEmpty
            && active.allSatisfy { $0.startedAt.map { now.timeIntervalSince(clock.date($0)) > 60 } ?? false }
    }

    public var isRetrying: Bool { active.contains { $0.state == SyncMovingFile.State.retrying } }

    public var stateText: String {
        if isRetrying { return "Retrying a part" }
        return switch phase {
        case Phase.finishing: "Finishing"
        case Phase.preparing, Phase.comparing: "Comparing"
        default: "Syncing"
        }
    }

    /// "40 to 50 min left"; nil until the server can tell.
    public var timeLeftText: String? {
        guard let left = timeLeft else { return nil }
        let low = SyncText.roughly(left.lowSeconds)
        let high = SyncText.roughly(left.highSeconds)
        if low == high { return left.highSeconds < 60 ? "\(high) left" : "about \(high) left" }
        if left.lowSeconds < 60 { return "up to \(high) left" }
        // "40 to 50 min", but "50 min to 1 h 10 min".
        let bothMinutes = !low.contains("h") && !high.contains("h") && low.hasSuffix(" min") && high.hasSuffix(" min")
        return "\(bothMinutes ? String(low.dropLast(4)) : low) to \(high) left"
    }

    /// Why the end takes longer than the speed now suggests, when it does.
    public var slowEndText: String? {
        guard let alone = timeLeft?.alone else { return nil }
        let speed = SyncText.speed(alone.bytesPerSecond)
        if waiting.files == 0, Int64(active.count) + activeHidden <= alone.files {
            return alone.files == 1 ? "One file is left. A single upload runs at about \(speed) here."
                : "Only \(BucketText.files(alone.files)) are left, at about \(speed) together."
        }
        return alone.files == 1 ? "The last large file goes alone, at about \(speed), so the end is slower than now."
            : "The last \(alone.files.formatted()) large files go at about \(speed) together, so the end is slower than now."
    }

    /// "407.1 GB of 642 GB"; nil for a round without bytes.
    public var amountText: String? {
        total.bytes > 0 ? "\(SyncText.size(bytesMoved)) of \(SyncText.size(total.bytes))" : nil
    }

    public var filesText: String {
        total.files > 0 ? "\(done.files.formatted()) of \(BucketText.files(total.files))"
            : "\(removalsDone.formatted()) of \(removals.formatted()) deleted"
    }
}

// MARK: - A file

extension WsModel.SyncFile {
    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// 0…1. A file that isn't on the server is fetched from another bucket first: half its way each.
    public var fraction: Double {
        guard let bytesFetched else { return share(bytesDone, of: bytes) }
        return (share(bytesFetched, of: bytes) + share(bytesDone, of: bytes)) / 2
    }

    public var isFetching: Bool { bytesFetched != nil && bytesDone == 0 }

    public var amountText: String {
        "\(SyncText.size(isFetching ? bytesFetched ?? 0 : bytesDone)) of \(SyncText.size(bytes))"
    }

    /// What went wrong with a part and when it goes again; nil when nothing did.
    public func retryText(clock: ServerClock, now: Date) -> String? {
        guard let retry else { return nil }
        let why = retry.cause == Retry.Cause.connection ? "The connection dropped" : "The provider asked to slow down"
        let wait = clock.seconds(until: retry.nextTryAt, now: now)
        return "\(why) at part \(retry.part.formatted()) of \(retry.parts.formatted()). "
            + (wait > 0 ? "That part goes again \(SyncText.soon(wait))" : "That part goes again now")
            + " (retry \(retry.attempt) of \(retry.attempts)); the parts before it are kept."
    }
}

// MARK: - A bucket

extension WsModel.SyncRemoteProgress {
    public var title: String { SyncText.copyTitle(name: name, provider: provider, tier: storageTier) }

    /// The running round, when it has something to do.
    public var round: SyncRound? { running.flatMap { $0.hasWork ? $0 : nil } }

    /// The last round, when some of its files failed and no running round took them up yet.
    public var failedRound: SyncRound? { round == nil ? last.flatMap { $0.failed.files > 0 ? $0 : nil } : nil }

    public func sign(clock: ServerClock, now: Date) -> SyncSign? {
        guard let round else { return failedRound == nil ? nil : .trouble }
        return round.failed.files > 0 || round.isStuck(clock: clock, now: now) ? .trouble : .moving
    }

    public func nextText(clock: ServerClock, now: Date) -> String {
        switch next.state {
        case Next.State.scheduled:
            guard let due = next.dueAt else { return "Next round soon" }
            let wait = clock.seconds(until: due, now: now)
            return wait > 0 ? "Next round \(SyncText.soon(wait))" : "Next round starts now"
        case Next.State.afterRunning:
            return next.afterSeconds.map { "Next round \(SyncText.roughly($0)) after this one" } ?? "Next round after this one"
        case Next.State.starting: return "Next round waits for a free place"
        default: return BucketState(state) == .paused ? "Paused" : "Sync is off"
        }
    }
}

// MARK: - A copy

extension WsModel.SyncRemoteParity {
    public var title: String { SyncText.copyTitle(name: name, provider: provider, tier: storageTier) }

    public var lackingFiles: Int64 { all.files - held.files }
    public var isComplete: Bool { lackingFiles <= 0 }

    /// 0…1; never 1 while something is missing.
    public var fraction: Double {
        if isComplete { return 1 }
        return min(all.bytes > 0 ? share(held.bytes, of: all.bytes) : share(held.files, of: all.files), 0.999)
    }

    /// The bar's first part: what the provider vouches for. The rest up to ``fraction`` only the server's records say.
    public var confirmedFraction: Double {
        let records = held.bytes > 0 ? share(proof.records.bytes, of: held.bytes) : share(proof.records.files, of: held.files)
        return fraction * (1 - records)
    }

    public var filesText: String {
        if all.files == 0 { return "No files yet" }
        return isComplete ? "All \(BucketText.files(all.files))" : "\(held.files.formatted()) of \(BucketText.files(all.files))"
    }

    public var amountText: String {
        isComplete ? SyncText.size(all.bytes) : "\(Int(fraction * 100))%, \(SyncText.size(all.bytes - held.bytes)) missing"
    }

    /// What says that the files are there, strongest first. The server's own records are never called the provider's word.
    public func evidence(now: Date) -> [String] {
        func many(_ count: Int64) -> String {
            count == held.files ? (count == 1 ? "the file" : "all \(count.formatted())") : BucketText.files(count)
        }
        var lines: [String] = []
        if proof.listed.files > 0 {
            let when = listedAt.map { " of \(SyncCopy.day($0, now: now))" } ?? ""
            lines.append("In the provider's own list\(when): \(many(proof.listed.files)).")
        }
        if proof.checksum.files > 0 {
            lines.append("Upload confirmed by the provider's checksum: \(many(proof.checksum.files)).")
        }
        if proof.records.files > 0 { lines.append("Known only from the server's records: \(many(proof.records.files)).") }
        return lines
    }

    /// "today, 2:07 PM", "Dec 21, 2026".
    static func day(_ epoch: Int64, now: Date) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        return Calendar.current.isDate(date, inSameDayAs: now) ? "today, \(date.formatted(date: .omitted, time: .shortened))"
            : date.formatted(date: .abbreviated, time: .omitted)
    }

    public func lastFullSyncText(now: Date) -> String {
        lastSuccessAt.map { "Last full sync \(SyncCopy.day($0, now: now))" } ?? "No full sync yet"
    }
}

/// Why a file isn't in a bucket.
public enum SyncMissingReason: Hashable, Sendable {
    case lost, conflict, failed, unavailable, archived, notSent, sending, waiting, incoming, inUse
    /// A reason this version doesn't know, as the server wrote it.
    case other(String)

    public init(_ raw: String) {
        self = switch raw {
        case "lost": .lost
        case "conflict": .conflict
        case "failed": .failed
        case "unavailable": .unavailable
        case "archived": .archived
        case "not_sent": .notSent
        case "sending": .sending
        case "waiting": .waiting
        case "incoming": .incoming
        case "in_use": .inUse
        default: .other(raw)
        }
    }

    public var label: String {
        switch self {
        case .lost: "in no copy at all"
        case .conflict: "waiting for a decision (conflict)"
        case .failed: "failed, tried again next round"
        case .unavailable: "only in a bucket that can't be read now"
        case .archived: "only in an archive, not restored"
        case .notSent: "not sent by this sync policy"
        case .sending: "on the way now"
        case .waiting: "waiting to be sent"
        case .incoming: "newer in the bucket"
        case .inUse: "being written, sent afterwards"
        case .other(let raw): raw.replacingOccurrences(of: "_", with: " ")
        }
    }

    public enum Weight: Sendable { case bad, needsSomebody, comesRight }
    public var weight: Weight {
        switch self {
        case .lost, .failed: .bad
        case .conflict, .unavailable, .archived: .needsSomebody
        case .notSent, .sending, .waiting, .incoming, .inUse, .other: .comesRight
        }
    }
}
