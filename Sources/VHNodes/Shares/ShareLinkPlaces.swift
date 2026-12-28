import Foundation
public import VHContract

/// Where a link can open: at the node's own public addresses, or at those of a linked server that hands out its links
/// (`package.options`; the server's design/sharing/links.md). Grouped by server, one line for each address.
public struct ShareLinkPlaces: Hashable, Sendable {
    /// What a link is given: a server and one of its addresses.
    public struct Place: Hashable, Sendable {
        /// The linked server; nil is the node that has the files.
        public var serverID: String?
        /// "https://files.example.com". nil: the node has no public one, so its links work in its own network.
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
        public var name: String
        public var addresses: [String]
        /// Why nothing can be given to it now.
        public var unavailable: String?

        public var id: String { serverID ?? "" }

        public init(serverID: String?, name: String, addresses: [String], unavailable: String? = nil) {
            self.serverID = serverID
            self.name = name
            self.addresses = addresses
            self.unavailable = unavailable
        }

        public var places: [Place] {
            addresses.isEmpty ? [Place(serverID: serverID)] : addresses.map { Place(serverID: serverID, address: $0) }
        }
    }

    /// The node itself first.
    public var servers: [Server]

    public init(servers: [Server]) {
        self.servers = servers
    }

    /// `current`: the place the link has now, which stays on the list even when it can't be chosen any more.
    public init(_ options: Ws.Package.Options.Response?, vaultID: Int64?, nodeName: String, current: Server? = nil) {
        servers = [Server(serverID: nil, name: nodeName, addresses: [options?.origin].compactMap(\.self))]
        if let options, let vaultID, options.serverVaults.contains(vaultID) {
            servers += options.servers.filter(\.shareLinks).map {
                Server(serverID: $0.nodeID, name: $0.name, addresses: [$0.url].compactMap(\.self),
                       unavailable: $0.url == nil ? "Not available at the moment" : nil)
            }
        }
        if let current, !servers.contains(where: { $0.serverID == current.serverID }) { servers.append(current) }
    }

    /// Whether there is anything to choose; with one address there is only that to say.
    public var hasChoice: Bool { servers.flatMap(\.places).count > 1 }

    public func server(of place: Place) -> Server? { servers.first { $0.serverID == place.serverID } }

    /// The place as it is on the list now: a server whose address changed is still that server.
    public func resolved(_ place: Place) -> Place {
        guard let server = server(of: place) else { return servers.first?.places.first ?? Place() }
        return server.places.contains(place) ? place : server.places[0]
    }

    /// Where a new link starts: what was chosen last, else the first address that people can reach.
    public func start(last: Place?) -> Place {
        if let last, let server = server(of: last), server.unavailable == nil,
           server.serverID == nil || !server.addresses.isEmpty {
            return resolved(last)
        }
        let reachable = servers.first { !$0.addresses.isEmpty && $0.unavailable == nil }
        return (reachable ?? servers.first)?.places.first ?? Place()
    }

    /// The host of an address, with its port when it has one: "files.example.com".
    public static func host(_ address: String) -> String {
        guard let url = URL(string: address), let host = url.host() else { return address }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    /// A line of the list.
    public static func title(_ place: Place) -> String {
        if let address = place.address { return host(address) }
        return place.serverID == nil ? "Only in its own network" : "Not available at the moment"
    }
}

extension WsModel.ShareLink {
    /// The linked server it opens at.
    public var throughServer: ShareLinkPlaces.Server? {
        via.map {
            .init(serverID: $0.nodeID, name: $0.name, addresses: [$0.url].compactMap(\.self),
                  unavailable: viaDenied == true ? "Not allowed any more" : $0.url == nil ? "Not available at the moment" : nil)
        }
    }

    /// It is given to a linked server that doesn't hand it out: nobody can open it.
    public var opensNowhere: Bool { throughServer?.unavailable != nil }

    /// "files.example.com on Relay"; nil for a link that opens at the node itself.
    public var opensAt: String? {
        throughServer.map { server in
            server.addresses.first.map { "\(ShareLinkPlaces.host($0)) on \(server.name)" } ?? server.name
        }
    }
}
