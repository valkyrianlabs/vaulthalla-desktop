public import Foundation

/// A Vaulthalla deployment as Desktop knows it. The record is persisted (Application Support); nothing in it is
/// secret. The device's private key lives in the Keychain under `deviceKeyTag`, never here.
public struct Node: Identifiable, Codable, Hashable, Sendable {
    /// The daemon's install id, learned when pairing completes. Before that, a locally generated placeholder.
    public var id: NodeID
    /// What the operator calls it ("vh-storage", "Home lab"). Defaults to the name the daemon advertises.
    public var displayName: String
    public var endpoint: NodeEndpoint
    public var pairing: PairingState
    /// Whether the operator chose `displayName` (typed it, or renamed the node). When false, pairing replaces it with
    /// the name the daemon reports.
    public var isNamedByUser: Bool
    /// The daemon's install id, reported when pairing is approved. `id` stays the local one, because the device key
    /// in the Keychain is filed under it.
    public var serverNodeID: String?
    /// The server key the daemon announced it will switch to (design/pairing.md §5), accepted as a second pin until
    /// the switch, then promoted.
    public var nextServerSPKISHA256: Data?
    /// The addresses the node advertised for its device listener (`device.endpoints`, the server's transfer protocol
    /// §1.1), as the credential owner last saved them. `endpoint` stays the address the operator entered; the
    /// selector (`VHNodes.EndpointSelector`) probes these too and connects to the best one that proves the pinned key.
    public var endpoints: [AdvertisedEndpoint]
    /// The endpoint a Device session last came up on.
    public var lastGood: LastGoodEndpoint?
    /// When the advertised list last changed: the `device.endpoints` answer's `generated_at`, else when it was saved.
    public var lastAdvertisedAt: Date?
    /// AI apps' own pairings with this node, by client (`AgentClient.rawValue`; ``AgentIdentity``).
    public var agentIdentities: [String: AgentIdentity]
    /// Revocations of AI apps' devices this node still owes (it was unreachable when they were removed).
    public var pendingAgentRevocations: [PendingAgentRevocation]
    /// The pairing attempt whose code was last shown, kept until the node is paired (or the attempt is denied or
    /// expires) so an approval the app didn't live to hear can be finished (`VHNodes.PairingRecovery`).
    public var pairingAttempt: PairingAttempt?

    public init(
        id: NodeID, displayName: String, endpoint: NodeEndpoint, pairing: PairingState = .unpaired,
        isNamedByUser: Bool = false, serverNodeID: String? = nil, nextServerSPKISHA256: Data? = nil,
        endpoints: [AdvertisedEndpoint] = [], lastGood: LastGoodEndpoint? = nil, lastAdvertisedAt: Date? = nil,
        agentIdentities: [String: AgentIdentity] = [:], pendingAgentRevocations: [PendingAgentRevocation] = [],
        pairingAttempt: PairingAttempt? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.endpoint = endpoint
        self.pairing = pairing
        self.isNamedByUser = isNamedByUser
        self.serverNodeID = serverNodeID
        self.nextServerSPKISHA256 = nextServerSPKISHA256
        self.endpoints = endpoints
        self.lastGood = lastGood
        self.lastAdvertisedAt = lastAdvertisedAt
        self.agentIdentities = agentIdentities
        self.pendingAgentRevocations = pendingAgentRevocations
        self.pairingAttempt = pairingAttempt
    }

    // Spelled out so records written before a member existed still load: the newer members are optional on disk.
    private enum CodingKeys: String, CodingKey {
        case id, displayName, endpoint, pairing, isNamedByUser, serverNodeID, nextServerSPKISHA256
        case endpoints, lastGood, lastAdvertisedAt, agentIdentities, pendingAgentRevocations, pairingAttempt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(NodeID.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        endpoint = try container.decode(NodeEndpoint.self, forKey: .endpoint)
        pairing = try container.decode(PairingState.self, forKey: .pairing)
        isNamedByUser = try container.decodeIfPresent(Bool.self, forKey: .isNamedByUser) ?? false
        serverNodeID = try container.decodeIfPresent(String.self, forKey: .serverNodeID)
        nextServerSPKISHA256 = try container.decodeIfPresent(Data.self, forKey: .nextServerSPKISHA256)
        // Routing hints, never worth losing the record over: a malformed entry is dropped, not fatal.
        endpoints = (try? container.decodeIfPresent(LossyArray<AdvertisedEndpoint>.self, forKey: .endpoints))?
            .elements ?? []
        lastGood = try? container.decodeIfPresent(LastGoodEndpoint.self, forKey: .lastGood)
        lastAdvertisedAt = try? container.decodeIfPresent(Date.self, forKey: .lastAdvertisedAt)
        // Credentials, unlike routing hints: a malformed entry fails the record rather than being dropped silently.
        agentIdentities = try container.decodeIfPresent([String: AgentIdentity].self, forKey: .agentIdentities) ?? [:]
        pendingAgentRevocations = try container.decodeIfPresent([PendingAgentRevocation].self,
                                                                forKey: .pendingAgentRevocations) ?? []
        // A hint for finishing an interrupted pairing, never worth losing the record over.
        pairingAttempt = try? container.decodeIfPresent(PairingAttempt.self, forKey: .pairingAttempt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(endpoint, forKey: .endpoint)
        try container.encode(pairing, forKey: .pairing)
        try container.encode(isNamedByUser, forKey: .isNamedByUser)
        try container.encodeIfPresent(serverNodeID, forKey: .serverNodeID)
        try container.encodeIfPresent(nextServerSPKISHA256, forKey: .nextServerSPKISHA256)
        // Left out while empty, so records without routing hints stay as they were.
        if !endpoints.isEmpty { try container.encode(endpoints, forKey: .endpoints) }
        try container.encodeIfPresent(lastGood, forKey: .lastGood)
        try container.encodeIfPresent(lastAdvertisedAt, forKey: .lastAdvertisedAt)
        // Left out while empty, so a record without AI app pairings is byte for byte what the previous version wrote.
        if !agentIdentities.isEmpty { try container.encode(agentIdentities, forKey: .agentIdentities) }
        if !pendingAgentRevocations.isEmpty {
            try container.encode(pendingAgentRevocations, forKey: .pendingAgentRevocations)
        }
        try container.encodeIfPresent(pairingAttempt, forKey: .pairingAttempt)
    }
}

/// A pairing attempt whose code was on screen (design/pairing.md §3): the server key the code was computed with and
/// the device key that asked. Nothing in it is secret. If the owner approves after the app quit or crashed, the key
/// is a device on the node while this Mac still shows the node unpaired; the attempt says which server key to pin
/// when finishing, because it is the one the person's code comparison vouched for.
public struct PairingAttempt: Codable, Hashable, Sendable {
    public var serverSPKISHA256: Data
    public var deviceID: String
    public var at: Date

    public init(serverSPKISHA256: Data, deviceID: String, at: Date) {
        self.serverSPKISHA256 = serverSPKISHA256
        self.deviceID = deviceID
        self.at = at
    }
}

public struct NodeID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static func local() -> NodeID { NodeID(rawValue: "local-\(UUID().uuidString.lowercased())") }
    public var description: String { rawValue }
}

/// Where the daemon's device listener answers (design/architecture.md §2, S1).
public struct NodeEndpoint: Codable, Hashable, Sendable, CustomStringConvertible {
    public static let defaultDevicePort: UInt16 = 36972

    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16 = NodeEndpoint.defaultDevicePort) {
        self.host = host
        self.port = port
    }

    /// Parses what an operator types: `host`, `host:port`, `[v6]:port`, or a URL whose scheme is ignored.
    public init?(parsing input: String) {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let schemeEnd = text.range(of: "://") { text = String(text[schemeEnd.upperBound...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        guard !text.isEmpty else { return nil }

        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            guard !host.isEmpty else { return nil }
            if rest.isEmpty { self.init(host: host); return }
            guard rest.first == ":", let port = UInt16(rest.dropFirst()), port > 0 else { return nil }
            self.init(host: host, port: port)
            return
        }

        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            self.init(host: text)
        case 2:
            guard !parts[0].isEmpty, let port = UInt16(parts[1]), port > 0 else { return nil }
            self.init(host: String(parts[0]), port: port)
        default:
            // A bare IPv6 address without brackets carries no port.
            self.init(host: text)
        }
    }

    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

public enum PairingState: Codable, Hashable, Sendable {
    case unpaired
    /// Waiting for approval on the node. `code` is the 6-digit SAS both sides show (design/architecture.md §4).
    case pending(code: String)
    /// Mutual trust established: the daemon knows our SPKI, we pin the server's.
    case paired(serverSPKISHA256: Data, deviceID: String, since: Date)
    /// The node refused our certificate after we were paired.
    case revoked(at: Date)
}
