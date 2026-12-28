import VHContract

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

    public init(allow: Bool? = nil, serve: Bool? = nil, peerServes: Bool? = nil, peerAllows: Bool? = nil,
                addresses: [String] = [], asks: [Direction] = []) {
        self.allow = allow
        self.serve = serve
        self.peerServes = peerServes
        self.peerAllows = peerAllows
        self.addresses = addresses
        self.asks = asks
    }

    init(_ row: Ws.Peer.List.Response.Peer.ProxyMirror) {
        self.init(allow: row.allow, serve: row.serve, peerServes: row.peerServes, peerAllows: row.peerAllows,
                  addresses: row.addresses, asks: row.asks.compactMap(Direction.init))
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
        return hosts.isEmpty ? "\(name) hands out this server’s links, but has no public address yet"
            : "\(name) hands out this server’s links at \(hosts)"
    }
}
