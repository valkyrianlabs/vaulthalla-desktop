public import Foundation
public import VHContract
public import VHCore
public import VHTransport

// What became of the downloads of a share link or a gift (`share.transfer.*`, capability `share.transfers`; the server's
// design/sharing/transfers.md), worded like the web console (web/src/features/transfers/model.ts).

/// One `share.transfer.noticed` push: a download of a link of this account is complete, or was interrupted and hasn't
/// gone on for half an hour. The server sends it to every signed-in session of whoever made the link.
public struct ShareTransferNoticed: Sendable, Hashable {
    /// The unsolicited frame's command.
    public static let command = "share.transfer.noticed"

    public var notice: WsModel.ShareTransferNotice

    public init(notice: WsModel.ShareTransferNotice) {
        self.notice = notice
    }

    /// The event in an unsolicited frame; nil for any other frame, or one this version can't read.
    public init?(_ message: UnsolicitedMessage) {
        guard message.command == Self.command, message.requestId == nil, let notice = message.data?["notice"],
              let encoded = try? JSONEncoder().encode(notice),
              let decoded = try? JSONDecoder().decode(WsModel.ShareTransferNotice.self, from: encoded) else { return nil }
        self.init(notice: decoded)
    }
}

public enum ShareTransferText {
    public typealias Transfer = WsModel.ShareTransfer

    public static func label(_ state: String) -> String {
        switch state {
        case Transfer.State.running: "Downloading"
        case Transfer.State.interrupted: "Interrupted"
        case Transfer.State.complete: "Complete"
        default: state.capitalized
        }
    }

    public static func reason(_ transfer: Transfer) -> String? {
        switch transfer.reason {
        case Transfer.Reason.left?: "Their connection was closed, or it broke off."
        case Transfer.Reason.stalled?: "Their computer took nothing for too long. It may have gone to sleep."
        case Transfer.Reason.linkClosed?: "The link was paused, ended or changed."
        case Transfer.Reason.serverStopped?: "The server was stopped or restarted."
        case Transfer.Reason.unreadable?: "A file couldn’t be read. Look at the server’s log."
        default: nil
        }
    }

    /// Whole percent, and 100 only for all of it.
    public static func percent(_ transfer: Transfer) -> Int {
        if transfer.state == Transfer.State.complete || transfer.sizeBytes <= 0 { return 100 }
        return min(99, Int(100 * Double(transfer.sentBytes) / Double(transfer.sizeBytes)))
    }

    public static func who(_ transfer: Transfer) -> String {
        transfer.email ?? "Somebody with \(transfer.userAgent.map(agent) ?? "an unknown program")"
    }

    /// "Mozilla/5.0 (Macintosh; …) … Chrome/131…" as "Chrome on macOS". A hint only: it is what the browser said.
    static func agent(_ text: String) -> String {
        func first(_ names: [(String, String)]) -> String? { names.first { text.contains($0.0) }?.1 }
        let browser = first([("Edg/", "Edge"), ("Firefox/", "Firefox"), ("Chrome/", "Chrome"), ("Safari/", "Safari")])
        let system = first([("Windows", "Windows"), ("iPhone", "iOS"), ("iPad", "iOS"), ("Mac OS X", "macOS"),
                            ("Macintosh", "macOS"), ("Android", "Android"), ("Linux", "Linux")])
        if let browser, let system { return "\(browser) on \(system)" }
        return browser ?? system ?? (text.isEmpty ? "an unknown program" : text)
    }

    /// How far, how fast, or since when.
    public static func progress(_ transfer: Transfer, now: Date = .now, locale: Locale = .current) -> String {
        let sent = "\(percent(transfer))% of \(ByteSize.text(transfer.sizeBytes, locale: locale))"
        let ended = Date(timeIntervalSince1970: TimeInterval(transfer.endedAt ?? transfer.movedAt))
        switch transfer.state {
        case Transfer.State.running:
            guard let speed = transfer.speed, speed > 0 else { return "\(sent) · waiting" }
            return [sent, ByteSize.rate(Double(speed), locale: locale), left(transfer, speed: speed)].joined(separator: " · ")
        case Transfer.State.complete:
            return "all of it (\(ByteSize.text(transfer.sizeBytes, locale: locale))), "
                + ended.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale))
        default:
            let style = Date.RelativeFormatStyle(presentation: .named, unitsStyle: .wide, locale: locale)
            return "stopped at \(sent), \(now.timeIntervalSince(ended) < 60 ? "just now" : ended.formatted(style))"
        }
    }

    /// For a table: "Downloading 42%", "Stopped at 51%", "Complete".
    public static func brief(_ transfer: Transfer) -> String {
        switch transfer.state {
        case Transfer.State.running: "Downloading \(percent(transfer))%"
        case Transfer.State.interrupted: "Stopped at \(percent(transfer))%"
        default: label(transfer.state)
        }
    }

    private static func left(_ transfer: Transfer, speed: Int64) -> String {
        let seconds = Double(transfer.sizeBytes - transfer.sentBytes) / Double(speed)
        return switch seconds {
        case ..<60: "less than a minute left"
        case ..<3600: "about \(Int((seconds / 60).rounded())) min left"
        case ..<(36 * 3600): "about \(Int((seconds / 3600).rounded())) h left"
        default: "about \(Int((seconds / 86_400).rounded())) days left"
        }
    }

    /// "Downloading 42% of 310 GB · 18.9 MB/s · about 3 h left, and 1 more"; nil when nobody downloaded it yet.
    public static func line(_ transfers: WsModel.ShareTransfers?, now: Date = .now, locale: Locale = .current) -> String? {
        guard let transfers, let latest = transfers.latest else { return nil }
        let others = transfers.running + transfers.interrupted + transfers.complete - 1
        return "\(label(latest.state)): \(progress(latest, now: now, locale: locale))"
            + (others > 0 ? ", and \(others.formatted(.number.locale(locale))) more" : "")
    }
}

/// The notification about one download. Whether it is posted is the app's to say: a node can be muted, and the kind of
/// notification switched off. The link's own switch is the server's.
public struct ShareTransferNotification: Hashable, Sendable {
    public var id: String
    public var title: String
    public var body: String

    /// One per download: that it is complete replaces that it had stopped.
    public init(_ notice: WsModel.ShareTransferNotice, node: NodeID) {
        let transfer = notice.transfer
        let what = notice.shareName.isEmpty ? transfer.name : notice.shareName
        let who = transfer.email ?? "Somebody"
        id = "\(node.rawValue)|\(FleetNotice.shareDownloads.rawValue)|\(transfer.id)"
        if notice.kind == WsModel.ShareTransferNotice.Kind.complete {
            title = "“\(what)” was downloaded"
            body = "\(who) has all of it."
        } else {
            title = "A download of “\(what)” stopped"
            body = "\(who) got \(ShareTransferText.percent(transfer))% and hasn’t gone on for half an hour. As long as the link "
                + "works, it goes on where it stopped."
        }
    }

    /// What to say after a while away: each by itself, or one for all when there are many.
    public static func missed(_ notices: [WsModel.ShareTransferNotice], node: NodeID, nodeName: String) -> [Self] {
        if notices.count <= 3 { return notices.map { Self($0, node: node) } }
        var all = Self(notices[0], node: node)
        all.id = "\(node.rawValue)|\(FleetNotice.shareDownloads.rawValue)|missed"
        all.title = "\(notices.count.formatted()) downloads of your links"
        all.body = "They were completed or stopped while this Mac was away. See Shares on \(nodeName)."
        return [all]
    }
}

/// How far this Mac has heard about downloads on each node: the server's time of the last answer or push.
public struct ShareTransfersSeen {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ node: NodeID) -> String { "shares.transfersSeen.\(node.rawValue)" }

    /// nil: never asked. What happened before that is no news.
    public func last(_ node: NodeID) -> Int64? { (defaults.object(forKey: key(node)) as? NSNumber)?.int64Value }

    public func heard(_ node: NodeID, at time: Int64) {
        if time > last(node) ?? 0 { defaults.set(time, forKey: key(node)) }
    }

    public func forget(_ node: NodeID) { defaults.removeObject(forKey: key(node)) }
}
