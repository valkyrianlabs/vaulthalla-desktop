public import Foundation
public import VHContract
public import VHCore
public import VHTransport

// A server that hands out another's links (Proxy Mirror) may have a quota for that. What doesn't fit is refused there before it
// starts. The node whose link it is says so in these words, like the web console (web/src/features/shares/ThroughNotes.tsx and
// features/transfers/model.ts).

public enum ShareQuotaText {
    /// "3 TB per day".
    static func perPeriod(_ volume: Int64, _ period: String, locale: Locale) -> String {
        typealias Period = WsModel.ShareQuota.Period
        let name = switch period {
        case Period._1w: "week"
        case Period._1m: "month"
        default: "day"
        }
        return "\(ByteSize.text(volume, locale: locale)) per \(name)"
    }

    /// Said before a link of `bytes` is given to `server`; nil when it fits.
    public static func warning(bytes: Int64, quota: WsModel.ShareQuota?, server: String, locale: Locale = .current) -> String? {
        guard let quota, bytes > quota.left else { return nil }
        let size = ByteSize.text(bytes, locale: locale)
        let all = perPeriod(quota.volume, quota.period, locale: locale)
        if bytes > quota.volume {
            return "Nobody can download this through \(server): it is \(size), and the quota there is \(all). Whoever runs it can "
                + "raise that."
        }
        return "\(server) has \(ByteSize.text(quota.left, locale: locale)) of \(all) left for links now, and this is \(size). "
            + "Downloads are refused there until there is room again."
    }

    /// "A download was refused at Relay".
    public static func title(_ refused: WsModel.ShareRefusal, server: String) -> String {
        "\(refused.upload ? "An upload" : "A download") was refused at \(server)"
    }

    /// The numbers, from when there is room, and the reference by which the server's admin finds it.
    public static func text(_ refused: WsModel.ShareRefusal, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide).hour().minute().locale(locale)
        style.timeZone = timeZone
        let room = refused.room.map { "There is room from about \(Date(timeIntervalSince1970: TimeInterval($0)).formatted(style))." }
        return "It needed \(ByteSize.text(refused.needs, locale: locale)), and the share quota there had "
            + "\(ByteSize.text(refused.left, locale: locale)) of \(perPeriod(refused.volume, refused.period, locale: locale)) left. "
            + "\(room ?? "With that quota it can never start.") Reference: \(refused.reference)."
    }
}

/// One `share.download.refused` push: a linked server had no room for a download or an upload of a link or gift of this
/// account. The node sends it once an hour at most for each link.
public struct ShareDownloadRefused: Sendable, Hashable, Decodable {
    public static let command = "share.download.refused"

    public var shareID: String
    public var shareName: String
    /// The server that refused it.
    public var server: String
    public var refused: WsModel.ShareRefusal

    enum CodingKeys: String, CodingKey {
        case shareID = "share_id"
        case shareName = "share_name"
        case server, refused
    }

    /// The event in an unsolicited frame; nil for any other frame, or one this version can't read.
    public init?(_ message: UnsolicitedMessage) {
        guard message.command == Self.command, message.requestId == nil, let data = message.data,
              let encoded = try? JSONEncoder().encode(data),
              let decoded = try? JSONDecoder().decode(Self.self, from: encoded) else { return nil }
        self = decoded
    }
}

extension ShareTransferNotification {
    /// One per link: a later refusal replaces it.
    public init(_ event: ShareDownloadRefused, node: NodeID) {
        let title = ShareQuotaText.title(event.refused, server: event.server)
        id = "\(node.rawValue)|\(FleetNotice.shareDownloads.rawValue)|refused|\(event.shareID)"
        self.title = event.shareName.isEmpty ? title : "“\(event.shareName)”: \(title.prefix(1).lowercased())\(title.dropFirst())"
        body = ShareQuotaText.text(event.refused)
    }
}
