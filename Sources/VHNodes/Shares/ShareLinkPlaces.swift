import Foundation
public import VHContract

/// "Share through": where a link can open, at one of the node's own public addresses or at one of a linked server that
/// hands out its links, a **Proxy Mirror** (`share.through.options`; the server's design/sharing/proxy-mirror.md).
/// Grouped by server, one line for each address.
public struct ShareLinkPlaces: Hashable, Sendable {
    /// What a link is given: a server and one of its addresses.
    public struct Place: Hashable, Sendable {
        /// The linked server; nil is the node that has the files.
        public var serverID: String?
        /// "https://files.example.com". nil: the server's first one, or that it has none.
        public var address: String?

        public init(serverID: String? = nil, address: String? = nil) {
            self.serverID = serverID
            self.address = address
        }

        /// As one line for the preferences, to start the next link with.
        public var stored: String { "\(serverID ?? "")|\(address ?? "")" }

        public init(stored: String) {
            let parts = stored.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            serverID = parts[0].isEmpty ? nil : parts[0]
            address = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        }
    }

    public struct Server: Hashable, Sendable, Identifiable {
        /// nil is the node that has the files.
        public var serverID: String?
        /// Its number among the node's linked servers.
        public var peerID: Int64?
        public var name: String
        /// The first is its default.
        public var addresses: [String]
        /// Why nothing can be given to it now, short enough for the menu.
        public var unavailable: String?
        /// The same as a whole sentence, in the node's words.
        public var message: String?
        /// This account may allow it.
        public var canAllow: Bool

        public var id: String { serverID ?? "" }

        public init(serverID: String?, peerID: Int64? = nil, name: String, addresses: [String], unavailable: String? = nil,
                    message: String? = nil, canAllow: Bool = false) {
            self.serverID = serverID
            self.peerID = peerID
            self.name = name
            self.addresses = addresses
            self.unavailable = unavailable
            self.message = message
            self.canAllow = canAllow
        }

        public var places: [Place] {
            addresses.isEmpty ? [Place(serverID: serverID)] : addresses.map { Place(serverID: serverID, address: $0) }
        }
    }

    /// The node itself first.
    public var servers: [Server]
    /// Where the link that is changed opens now. It can stay there, whatever became of the place.
    public var current: Place?

    public init(servers: [Server], current: Place? = nil) {
        self.servers = servers
        self.current = current
    }

    public init(_ options: Ws.Share.Through.Options.Response?, nodeName: String, current: WsModel.ShareThrough? = nil) {
        typealias Fix = Ws.Share.Through.Options.Response.Server.Fix
        servers = (options?.servers ?? []).map {
            Server(serverID: $0.nodeID, peerID: $0.peer, name: $0.nodeID == nil ? nodeName : $0.name, addresses: $0.addresses,
                   unavailable: $0.problem.map(Self.short), message: $0.message, canAllow: $0.fix == Fix.allow && $0.peer != nil)
        }
        if servers.first?.serverID != nil || servers.isEmpty {
            servers.insert(Server(serverID: nil, name: nodeName, addresses: []), at: 0)
        }
        guard let current else { return }
        let place = Place(current)
        self.current = place
        if let index = servers.firstIndex(where: { $0.serverID == place.serverID }) {
            if let address = place.address, !servers[index].addresses.contains(address) {
                servers[index].addresses.append(address)
            }
        } else {
            servers.append(Server(serverID: place.serverID, name: current.name, addresses: [place.address].compactMap(\.self),
                                  unavailable: current.problem.map(Self.short), message: current.message))
        }
        // Its admin has ended this link there, so it can't be given to another address of that server either.
        if current.problem == WsModel.ShareThrough.Problem.stopped,
           let index = servers.firstIndex(where: { $0.serverID == place.serverID }) {
            servers[index].unavailable = Self.short(WsModel.ShareThrough.Problem.stopped)
            servers[index].message = current.message
        }
    }

    /// Whether there is anything to choose or to say; with one address there is only that.
    public var hasChoice: Bool { servers.count > 1 || servers.flatMap(\.places).count > 1 }

    public func server(of place: Place) -> Server? { servers.first { $0.serverID == place.serverID } }

    /// Whether a link can be given to it, or has it already.
    public func isOpen(_ place: Place) -> Bool {
        place == current || server(of: place).map { $0.unavailable == nil && $0.places.contains(place) } ?? false
    }

    /// The line that is selected for a place: itself while it is on the list, else that server's first one, else where a
    /// new link starts.
    public func resolved(_ place: Place) -> Place {
        if isOpen(place) { return place }
        if let first = server(of: place)?.places.first, isOpen(first) { return first }
        return start(last: nil)
    }

    /// Where a new link starts: what was chosen last, else the first address that people can reach.
    public func start(last: Place?) -> Place {
        if let last, isOpen(last) { return last }
        let open = servers.flatMap(\.places).filter(isOpen)
        return open.first { $0.address != nil } ?? open.first ?? Place()
    }

    /// A problem of `share.through.options` or of a link's `through`, in the few words a menu has room for. One this app
    /// doesn't know means that the link doesn't open there.
    static func short(_ problem: String) -> String {
        typealias Problem = WsModel.ShareThrough.Problem
        return switch problem {
        case Problem.unlinked: "Not linked any more"
        case Problem.update: "Needs an update"
        case Problem.off: "Not allowed yet"
        case Problem.asked: "Waiting for an answer there"
        case Problem.declined: "Switched off there"
        case Problem.noAddress: "Has no public address"
        case Problem.denied: "You may not share this way"
        case Problem.addressGone: "Not its address any more"
        case Problem.away: "Not connected right now"
        case Problem.stopped: "Stopped there"
        default: "Doesn’t open"
        }
    }

    /// The host of an address, with its port when it has one: "files.example.com".
    public static func host(_ address: String) -> String {
        guard let url = URL(string: address), let host = url.host() else { return address }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    /// A line of the list.
    public static func title(_ place: Place) -> String {
        if let address = place.address { return host(address) }
        return place.serverID == nil ? "Only in its own network" : "Has no address"
    }
}

extension ShareLinkPlaces.Place {
    public init(_ through: WsModel.ShareThrough?) {
        self.init(serverID: through?.nodeID, address: through?.address)
    }
}

extension WsModel.ShareThrough {
    /// Nobody can open the link there, and moving it is the way out. One whose server isn't connected opens again as soon
    /// as it is; one whose address was taken off the list may still open.
    public var opensNowhere: Bool {
        problem != nil && problem != Problem.away && problem != Problem.addressGone
    }

    /// "files.example.com on Relay", or only the address for the node's own; nil when it has none.
    public var title: String? {
        let host = address.map(ShareLinkPlaces.host)
        return nodeID == nil ? host : host.map { "\($0) on \(name)" } ?? name
    }

    /// What is wrong with it, in a few words for a table.
    public var state: String? {
        guard let problem else { return nil }
        return switch problem {
        case Problem.away: "Not connected"
        case Problem.addressGone: "Old address"
        case Problem.stopped: "Stopped by \(name)"
        case Problem.denied: "Not allowed"
        default: "Doesn’t open"
        }
    }
}
