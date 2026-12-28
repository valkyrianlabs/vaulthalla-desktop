import Foundation
import VHContract
import VHCore
public import VHTransport

/// The **Proxy Mirror** between a node and a server it is linked with, as the node sees it (`proxy_mirror` of
/// `peer.list`; the server's design/sharing/proxy-mirror.md): one of the two hands out the other's share links and gifts at
/// its own public address and keeps nothing. Not a mirrored vault. Each direction takes a yes from an admin of both.
public struct ProxyMirror: Hashable, Sendable {
    public enum Direction: String, Hashable, Sendable, CaseIterable, Identifiable {
        /// The other server may hand out this one's links.
        case allow
        /// This server hands out the other one's.
        case serve

        public var id: Self { self }

        public func title(with name: String) -> String {
            switch self {
            case .allow: "\(name) may hand out this server’s links"
            case .serve: "This server hands out \(name)’s links"
            }
        }

        /// What the other server's admin asks.
        public func question(from name: String) -> String {
            switch self {
            case .allow: "\(name) offers to hand out this server’s links"
            case .serve: "\(name) asks this server to hand out its links"
            }
        }
    }

    /// What is ticked while two servers are linked. What isn't stays unanswered; the other server has to agree.
    public struct Choice: Hashable, Sendable {
        public var allow: Bool
        public var serve: Bool

        public init(allow: Bool = false, serve: Bool = false) {
            self.allow = allow
            self.serve = serve
        }
    }

    /// The slowest limit a node takes, in bytes a second.
    public static let slowest: Int64 = 16_000

    /// What was answered here; nil: nothing yet.
    public var allow: Bool?
    public var serve: Bool?
    /// What the other server last said about the same two.
    public var peerServes: Bool?
    public var peerAllows: Bool?
    /// The other server's public addresses, while it hands out this one's links.
    public var addresses: [String]
    /// What the other server waits for an answer to.
    public var asks: [Direction]
    /// How fast this server sends through the other one, in bytes a second for everything together; nil: as fast as it goes.
    public var speed: Int64?

    public init(allow: Bool? = nil, serve: Bool? = nil, peerServes: Bool? = nil, peerAllows: Bool? = nil,
                addresses: [String] = [], asks: [Direction] = [], speed: Int64? = nil) {
        self.allow = allow
        self.serve = serve
        self.peerServes = peerServes
        self.peerAllows = peerAllows
        self.addresses = addresses
        self.asks = asks
        self.speed = speed
    }

    init(_ row: Ws.Peer.List.Response.Peer.ProxyMirror) {
        self.init(allow: row.allow, serve: row.serve, peerServes: row.peerServes, peerAllows: row.peerAllows,
                  addresses: row.addresses, asks: row.asks.compactMap(Direction.init), speed: row.speed)
    }

    /// Said yes to here.
    public func isAllowed(_ direction: Direction) -> Bool { (direction == .allow ? allow : serve) == true }

    /// Both said yes.
    public func isOn(_ direction: Direction) -> Bool {
        isAllowed(direction) && (direction == .allow ? peerServes : peerAllows) == true
    }

    /// How a direction that was switched on here stands, for the server's row; nil when it is off.
    public func status(_ direction: Direction, with name: String) -> String? {
        guard isAllowed(direction) else { return nil }
        guard isOn(direction) else {
            let theirs = direction == .allow ? peerServes : peerAllows
            return "\(direction.title(with: name)): " + (theirs == nil ? "waiting for an answer there" : "switched off there")
        }
        if direction == .serve { return direction.title(with: name) }
        let hosts = addresses.map(ShareLinkPlaces.host).joined(separator: " and ")
        let limit = speed.map { ", at \(ByteSize.rate(Double($0))) at most" } ?? ""
        return hosts.isEmpty ? "\(name) hands out this server’s links, but has no public address yet"
            : "\(name) hands out this server’s links at \(hosts)\(limit)"
    }
}

/// One `peer.proxy.asked` push, to the super admins who are signed in on a node: another server's admin switched the Proxy
/// Mirror on there and waits for the answer of this one. It stays on All Nodes until somebody answers.
public struct ProxyMirrorAsked: Sendable, Hashable, Decodable {
    public static let command = "peer.proxy.asked"

    /// The other server: its number among the node's linked servers, and its name there.
    public var peer: Int64
    public var name: String
    public var asks: [ProxyMirror.Direction]

    enum CodingKeys: String, CodingKey { case peer, name, asks }

    /// The event in an unsolicited frame; nil for any other frame, or one that asks nothing this version knows.
    public init?(_ message: UnsolicitedMessage) {
        guard message.command == Self.command, message.requestId == nil, let data = message.data,
              let encoded = try? JSONEncoder().encode(data),
              let decoded = try? JSONDecoder().decode(Self.self, from: encoded), !decoded.asks.isEmpty else { return nil }
        self = decoded
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        peer = try container.decode(Int64.self, forKey: .peer)
        name = try container.decode(String.self, forKey: .name)
        asks = try container.decode([String].self, forKey: .asks).compactMap(ProxyMirror.Direction.init)
    }
}

extension ProxyMirror.Choice {
    // nil when nothing is ticked: an older node doesn't know the member and would refuse it.
    var start: Nullable<Ws.Peer.Link.Start.Payload.Proxy>? {
        allow || serve ? .value(.init(serve: serve ? .value(true) : nil, allow: allow ? .value(true) : nil)) : nil
    }

    var approve: Nullable<Ws.Peer.Pairing.Approve.Payload.Proxy>? {
        allow || serve ? .value(.init(serve: serve ? .value(true) : nil, allow: allow ? .value(true) : nil)) : nil
    }
}
