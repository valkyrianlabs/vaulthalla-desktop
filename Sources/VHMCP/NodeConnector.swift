import Foundation
import Synchronization
import VHIdentity
public import VHContract
public import VHCore
public import VHNodes
public import VHTransport

/// One node's `/mcp` endpoint: POSTs one JSON-RPC message, returns the HTTP status and the decoded body (nil for
/// 202 and other empty answers). ``DeviceHTTPClient`` is the real one; tests may stand in their own.
public protocol NodeMCPTransport: Sendable {
    func post(_ message: JSONValue, protocolVersion: String?) async throws(DeviceHTTPError)
        -> (status: Int, body: JSONValue?)
    /// Cancels requests in flight and releases the connection.
    func invalidate()
}

extension DeviceHTTPClient: NodeMCPTransport {
    public func post(_ message: JSONValue, protocolVersion: String?) async throws(DeviceHTTPError)
        -> (status: Int, body: JSONValue?)
    {
        try await mcp(message, protocolVersion: protocolVersion)
    }
}

/// Why the bridge has no transport to a node.
public enum NodeConnectFailure: Error, Hashable, Sendable {
    case notPaired
    case revoked
    /// This Mac's key for the node isn't in the Keychain (pair again in Vaulthalla).
    case missingKey
    /// The Keychain refused the lookup (for a development build's file-keychain key: the access prompt was denied).
    case keychain(String)
    case invalidAddress
    /// The node registry can't be read.
    case registry(String)
    /// The AI app may not use the node (``CredentialFailure/unavailable(_:)``): the reason.
    case unavailable(String)

    /// The consumer's failure in the bridge's terms.
    public init(_ failure: CredentialFailure) {
        switch failure {
        case .unknownNode, .notPaired: self = .notPaired
        case .revoked: self = .revoked
        case .missingKey: self = .missingKey
        case .keychain(let detail): self = .keychain(detail)
        case .registry(let detail): self = .registry(detail)
        case .unavailable(let reason): self = .unavailable(reason)
        }
    }

    public var message: String {
        switch self {
        case .notPaired: "This Mac isn't paired with the node yet. Pair it in Vaulthalla."
        case .revoked: "The node revoked this Mac. Pair it again in Vaulthalla."
        case .missingKey: "This Mac's key for the node is missing. Pair it again in Vaulthalla."
        case .keychain(let detail): "This Mac's key for the node can't be read (\(detail))."
        case .invalidAddress: "The node's address can't be used."
        case .registry(let detail): "The saved node list can't be read (\(detail))."
        case .unavailable(let reason): reason
        }
    }
}

/// Makes the transport for a node.
public protocol NodeMCPConnector: Sendable {
    /// A transport presenting this Mac's identity for `node` and pinning the server's key. `idleTimeout` is how long
    /// a request may wait for the server to say anything.
    func connect(_ node: Node, idleTimeout: Duration) async throws(NodeConnectFailure) -> any NodeMCPTransport

    /// The node refused the last transport made for it (HTTP 403): the owner may have rotated this Mac's key or
    /// promoted a server pin since. Re-reads the credentials and makes a transport with them; returns the record it
    /// used, which may be newer than `node`. The default connects again with `node`.
    func reconnect(afterRefusalOf node: Node, idleTimeout: Duration) async throws(NodeConnectFailure)
        -> (transport: any NodeMCPTransport, node: Node)

    /// Whether the node announced `capability` in `meta.hello` (``NodeProtocol``): the bridge asks for `device.mcp`
    /// when `/mcp` answers 404, to tell a node without remote MCP from a refusal. Unknown for a legacy node, or when
    /// the node couldn't be asked; the default is unknown.
    func support(for capability: WsCapability, of node: Node) async -> ProtocolSupport
}

extension NodeMCPConnector {
    /// No negotiation: unknown, so a missing `/mcp` reads as before (an older daemon).
    public func support(for capability: WsCapability, of node: Node) async -> ProtocolSupport {
        .unknown
    }

    public func reconnect(afterRefusalOf node: Node, idleTimeout: Duration) async throws(NodeConnectFailure)
        -> (transport: any NodeMCPTransport, node: Node)
    {
        (try await connect(node, idleTimeout: idleTimeout), node)
    }
}

/// The app's trust: the device identity the credential owner created for the node (``DeviceKeys``: Secure Enclave in
/// the data protection keychain, or a development build's software key in the file keychain) and the server pins from
/// the node registry. A consumer (design/architecture.md §3, "Credential ownership"): it reads both through a
/// ``CredentialReader`` and creates, rotates, deletes and writes nothing. After a refusal it reloads the record and
/// the Keychain and presents the newest key that isn't the refused one (the owner's rotated key).
public struct KeychainNodeConnector: NodeMCPConnector {
    public let reader: CredentialReader
    public var keys: DeviceKeys { reader.keys }

    /// Each node's endpoint selection (the server's transfer protocol §2), made with the saved credentials and reused
    /// for a few minutes. Read-only: the bridge never saves routes; the app does.
    public let routes: RouteCache
    /// Which key was presented to which node, and when a connection is a repeat (``CredentialConnector``).
    private let core: CredentialConnector<KeychainCredentials>

    /// `registry`: where a reconnect after a refusal re-reads the record (nil: the bridge's record is used as given).
    /// `client` and `access`: the AI app served and its switches (``CredentialReader``): its own pairing where it has
    /// one, this Mac's only where the person chose it, nothing otherwise.
    public init(keys: DeviceKeys, registry: NodeStore? = nil, routes: RouteCache = RouteCache(),
                client: AgentClient? = nil, access: @escaping @Sendable () throws -> AgentAccess = { AgentAccess() }) {
        self.reader = CredentialReader(registry: registry, keys: keys, client: client, access: access)
        self.routes = routes
        self.core = CredentialConnector(source: KeychainCredentials(reader: reader, routes: routes))
    }

    public func connect(_ node: Node, idleTimeout: Duration) async throws(NodeConnectFailure)
        -> any NodeMCPTransport
    {
        try await core.connect(node, idleTimeout: idleTimeout)
    }

    public func reconnect(afterRefusalOf node: Node, idleTimeout: Duration) async throws(NodeConnectFailure)
        -> (transport: any NodeMCPTransport, node: Node)
    {
        try await core.reconnect(afterRefusalOf: node, idleTimeout: idleTimeout)
    }

    /// One ws connection with the saved credentials and `meta.hello` (``CredentialReader/negotiate(_:timeout:)``).
    public func support(for capability: WsCapability, of node: Node) async -> ProtocolSupport {
        guard let saved = try? await reader.load(node),
              let settled = await reader.negotiate(saved.routed(to: await routes.endpoint(for: saved)))
        else { return .unknown }
        return settled.supports(capability: capability)
    }
}

/// What a ``CredentialConnector`` presents to a node: the record it presents it with and the key's device id.
protocol PresentedCredentials: Sendable {
    var node: Node { get }
    var deviceID: String { get }
}

extension NodeCredentials: PresentedCredentials {
    var deviceID: String { identity.deviceID }
}

/// Where a ``CredentialConnector`` gets its credentials and transports. ``KeychainCredentials`` is the real one (the
/// Keychain through a ``CredentialReader``, a `DeviceHTTPClient`); tests stand in their own.
protocol CredentialSource: Sendable {
    associatedtype Credentials: PresentedCredentials
    /// The node's credentials as saved now.
    func load(_ node: Node) async throws(CredentialFailure) -> Credentials
    /// The credentials to retry with after the node refused the key with `refusedDeviceID` (nil: unknown).
    func reload(_ node: Node, refusing refusedDeviceID: String?) async throws(CredentialFailure) -> Credentials
    /// A transport presenting `credentials`. `reselectingRoute`: the node's last transport failed, so its endpoint is
    /// selected again.
    func transport(_ credentials: Credentials, reselectingRoute: Bool, idleTimeout: Duration)
        async throws(NodeConnectFailure) -> any NodeMCPTransport
}

/// The consumer's bookkeeping around a ``CredentialSource``: the device id last presented to each node, so a reload
/// after a refusal can tell the refused key from a newer one, and which nodes were connected before, so connecting
/// again selects the route again.
struct CredentialConnector<Source: CredentialSource>: NodeMCPConnector {
    let source: Source

    private final class Presented: Sendable {
        let ids = Mutex<[NodeID: String]>([:])
    }
    private final class Connected: Sendable {
        let ids = Mutex<Set<NodeID>>([])
    }
    /// The device id last presented to each node.
    private let presented = Presented()
    /// Nodes a transport was made for: connecting again means the last one failed.
    private let connected = Connected()

    init(source: Source) {
        self.source = source
    }

    func connect(_ node: Node, idleTimeout: Duration) async throws(NodeConnectFailure) -> any NodeMCPTransport {
        let credentials: Source.Credentials
        do {
            credentials = try await source.load(node)
        } catch {
            throw NodeConnectFailure(error)
        }
        let again = !connected.ids.withLock { $0.insert(node.id).inserted }
        return try await transport(credentials, reselectingRoute: again, idleTimeout: idleTimeout)
    }

    func reconnect(afterRefusalOf node: Node, idleTimeout: Duration) async throws(NodeConnectFailure)
        -> (transport: any NodeMCPTransport, node: Node)
    {
        let refused = presented.ids.withLock { $0[node.id] }
        let credentials: Source.Credentials
        do {
            credentials = try await source.reload(node, refusing: refused)
        } catch {
            throw NodeConnectFailure(error)
        }
        return (try await transport(credentials, reselectingRoute: false, idleTimeout: idleTimeout), credentials.node)
    }

    private func transport(_ credentials: Source.Credentials, reselectingRoute: Bool, idleTimeout: Duration)
        async throws(NodeConnectFailure) -> any NodeMCPTransport
    {
        let made = try await source.transport(credentials, reselectingRoute: reselectingRoute, idleTimeout: idleTimeout)
        presented.ids.withLock { $0[credentials.node.id] = credentials.deviceID }
        return made
    }
}

/// The Keychain's credentials, read through `reader`, over the endpoint `routes` selects (the configured one when
/// nothing proved the pin), as a `DeviceHTTPClient`.
struct KeychainCredentials: CredentialSource {
    let reader: CredentialReader
    let routes: RouteCache

    func load(_ node: Node) async throws(CredentialFailure) -> NodeCredentials {
        try await reader.load(node)
    }

    func reload(_ node: Node, refusing refusedDeviceID: String?) async throws(CredentialFailure) -> NodeCredentials {
        try await reader.reload(node, refusing: refusedDeviceID)
    }

    func transport(_ credentials: NodeCredentials, reselectingRoute: Bool, idleTimeout: Duration)
        async throws(NodeConnectFailure) -> any NodeMCPTransport
    {
        if reselectingRoute { await routes.invalidate(credentials.node.id) }
        let routed = credentials.routed(to: await routes.endpoint(for: credentials))
        do {
            return try DeviceHTTPClient(configuration: routed.laneConfiguration(timeout: idleTimeout))
        } catch {
            throw .invalidAddress
        }
    }
}
