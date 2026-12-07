public import Foundation
public import VHCore
public import VHIdentity
public import VHTransport
import VHContract
import Synchronization
import os

/// Why a pairing attempt stopped without an answer from the owner. `message` is written for the person pairing.
public enum PairingFailure: Error, Hashable, Sendable {
    /// No pairing window is open on the node (`no_pairing_window`): open one in the web console or with
    /// `vh device pair`, then try again.
    case noPairingWindow
    /// Too many attempts (`rate_limited`).
    case rateLimited
    /// The node knows this Mac's key (`conflict`): a live device, or a revoked one (the daemon doesn't say which).
    /// ``PairingRecovery`` decides what follows; it is shown only when that can't.
    case alreadyPaired
    /// The node's check of this Mac's request failed (`invalid`), e.g. the nonce didn't match the commitment.
    case rejected
    /// The node doesn't know the request (`device_unknown` on the pairing connection).
    case requestUnknown
    /// The server presented a different key during the attempt. Pairing stops: that is what an interception
    /// looks like.
    case serverIdentityChanged
    /// The server presented a different key than the pairing link (`vaulthalla://pair?spki=`) names. Nothing was sent.
    case unexpectedServerIdentity
    /// The listener couldn't be reached at all.
    case unreachable(endpoint: String)
    /// The connection kept dropping after the first contact.
    case connectionLost
    /// A request got no answer in time.
    case noAnswer
    /// The server and this build share no ws protocol version (`meta.hello` answered `protocol_unsupported`):
    /// nothing was requested. The mismatch says which side to update.
    case incompatible(ProtocolMismatch)
    /// The server answered something design/pairing.md doesn't allow.
    case protocolViolation(String)
    /// Any other refusal, with the server's text.
    case server(String)
    /// This Mac couldn't do its part (keys, randomness).
    case local(String)

    public var message: String {
        switch self {
        case .noPairingWindow:
            "No pairing window is open on the server."
        case .rateLimited:
            "Too many pairing attempts. Wait a minute, then try again."
        case .alreadyPaired:
            "The server already knows this Mac's key, and Vaulthalla couldn't finish pairing with it or replace it. "
                + "Try again; if it persists, revoke this Mac under Devices on the server and pair again."
        case .rejected:
            "The server couldn't verify this Mac's pairing request. Try again."
        case .requestUnknown:
            "The server doesn't know this pairing request any more. Try again."
        case .serverIdentityChanged:
            "The server's identity changed during pairing, so pairing stopped. Someone on the network may be "
                + "intercepting the connection."
        case .unexpectedServerIdentity:
            "The server at this address isn't the one the pairing link names, so pairing stopped and nothing was sent. "
                + "Check the address, or open the link from the server's own Pair a Device dialog again."
        case .unreachable(let endpoint):
            "Can't reach the Vaulthalla device listener at \(endpoint)."
        case .connectionLost:
            "The connection to the server kept dropping."
        case .noAnswer:
            "The server didn't answer in time."
        case .incompatible(let mismatch):
            mismatch.message
        case .protocolViolation(let detail):
            "The server answered in a way this version of Vaulthalla doesn't understand (\(detail))."
        case .server(let text):
            text
        case .local(let text):
            text
        }
    }
}

/// Pairs this Mac with one node (design/pairing.md §3) on a pairing-only TLS connection.
///
/// Before asking to pair it negotiates the protocol (`meta.hello`, design/architecture.md §3, "Protocol negotiation"):
/// a server whose range doesn't overlap this build's stops the attempt with ``PairingFailure/incompatible(_:)``
/// before anything is requested, so a Mac is never paired with a node it can't work with. A legacy server (≤ 1.18.0,
/// which refuses `meta.hello` on a pairing-only connection with `device_unknown`, like every command but
/// `device.pair.*`) pairs as before. What was settled is reported as ``State/negotiated(_:)``.
///
/// The server's key is trusted on first use and recorded; if the connection drops, the client reconnects pinned to
/// that key, so a different server makes the handshake fail and the attempt stops (`.serverIdentityChanged`).
/// Nothing is ever sent to a second key. With ``Configuration/expectedServerSPKI`` (from a `vaulthalla://pair` link,
/// the server's transfer protocol §1.2) every connection is pinned to that key from the start, and a server presenting
/// another one stops the attempt before anything is sent (`.unexpectedServerIdentity`); the code stays authoritative. The device commits to its nonce (`device.pair.request`), learns the
/// server's, reveals its own (`device.pair.confirm`), shows the SAS, and long-polls `device.pair.status` until the
/// owner decides.
///
/// Each ``start()`` runs one attempt with fresh nonces (the device key is reused); starting again cancels the previous
/// attempt, and so does ``cancel()`` or dropping the stream.
public final class PairingClient: Sendable {
    public enum State: Hashable, Sendable {
        case connecting
        /// What `meta.hello` settled on the pairing connection: the server's release and protocol, or legacy.
        /// Reported once per connection, before the request; not final.
        case negotiated(NodeProtocol)
        /// Show `code` ("Approve on <node>: 482 913") until the owner decides.
        case awaitingApproval(code: PairingCode)
        /// Pin `serverSPKI`, record the node as paired, and reconnect as a Device session.
        case approved(nodeID: String, nodeName: String, deviceID: String, serverSPKI: Data)
        case denied
        case expired
        case failed(PairingFailure)

        public var isFinal: Bool {
            switch self {
            case .connecting, .negotiated, .awaitingApproval: false
            case .approved, .denied, .expired, .failed: true
            }
        }
    }

    public struct Configuration: Sendable {
        public var endpoint: NodeEndpoint
        /// The server key a pairing link named (untrusted until the code matches): when set, a pairing connection
        /// presenting any other key is refused.
        public var expectedServerSPKI: Data?
        /// The name the owner sees in the approval list (the Mac's name), at most 64 characters.
        public var deviceName: String
        public var appVersion: String
        public var platform = "macOS"
        /// An approval key to register with the pairing (`approval_key`, its SPKI DER); nil: none. An AI app's own
        /// pairing never carries one.
        public var approvalKeySPKI: Data?
        /// The scope to ask for (`scope`, server 1.23 with `device.scope`); nil asks none (no limit beyond the account).
        /// Only an AI app's own pairing asks for one, and only of a node that announced the capability.
        public var scope: DeviceScope?
        /// Wait after an immediate `pending` before asking again (design/pairing.md §3).
        public var statusPause: Duration = .seconds(2)
        /// A `pending` that came back faster than this was not held by the daemon (no long poll).
        public var immediateReply: Duration = .seconds(1)
        /// How long one `device.pair.status` may be held (the daemon holds up to 20 s).
        public var statusTimeout: Duration = .seconds(25)
        public var requestTimeout: Duration = .seconds(15)
        public var connectTimeout: Duration = .seconds(8)
        /// Reconnects after a drop before the attempt gives up.
        public var maxReconnects = 5
        public var reconnectDelay: Duration = .milliseconds(500)

        public init(endpoint: NodeEndpoint, deviceName: String, appVersion: String) {
            self.endpoint = endpoint
            self.deviceName = deviceName
            self.appVersion = appVersion
        }
    }

    public let identity: DeviceIdentity
    public let configuration: Configuration

    private let task = Mutex<Task<Void, Never>?>(nil)
    private let log = Logger(subsystem: "sh.vaulthalla.app", category: "pairing")
    private let shown = ShownServerKey()

    /// The server key the code on screen was computed with, set before ``State/awaitingApproval(code:)`` is reported:
    /// what the app records as the `PairingAttempt` (``PairingRecovery``).
    public var shownServerSPKI: Data? { shown.value }

    public init(identity: DeviceIdentity, configuration: Configuration) {
        self.identity = identity
        self.configuration = configuration
    }

    deinit {
        task.withLock { $0?.cancel() }
    }

    /// Runs a new attempt and streams its states. The stream ends after a final state (`State.isFinal`).
    public func start() -> AsyncStream<State> {
        let (stream, continuation) = AsyncStream.makeStream(of: State.self, bufferingPolicy: .unbounded)
        let attempt = Task { [identity, configuration, log, shown] in
            let run = Attempt(identity: identity, configuration: configuration, log: log, shown: shown)
            await run.run { continuation.yield($0) }
            continuation.finish()
        }
        continuation.onTermination = { _ in attempt.cancel() }
        task.withLock { previous in
            previous?.cancel()
            previous = attempt
        }
        return stream
    }

    /// Stops the attempt in progress and closes its connection. The node keeps nothing from it.
    public func cancel() {
        task.withLock { $0?.cancel() }
    }
}

// MARK: - One attempt

/// The server SPKI seen on the pairing connection(s). The TLS verify block reports it on a Network.framework queue.
private final class ServerKeyRecord: Sendable {
    private let state: Mutex<(first: Data?, changed: Bool)>
    /// A pairing link's key: every connection is pinned to it from the start.
    let expected: Data?

    init(expected: Data?) {
        self.expected = expected.flatMap { $0.count == 32 ? $0 : nil }
        state = Mutex((self.expected, false))
    }

    func observe(_ spki: Data) {
        state.withLock { state in
            if let first = state.first {
                if first != spki { state.changed = true }
            } else {
                state.first = spki
            }
        }
    }

    var spki: Data? { state.withLock { $0.first } }
    var changed: Bool { state.withLock { $0.changed } }
}

/// The server key of the attempt whose code is shown (``PairingClient/shownServerSPKI``).
private final class ShownServerKey: Sendable {
    private let state = Mutex<Data?>(nil)
    var value: Data? { state.withLock { $0 } }
    func set(_ spki: Data) { state.withLock { $0 = spki } }
}

private struct Attempt {
    let identity: DeviceIdentity
    let configuration: PairingClient.Configuration
    let log: Logger
    let shown: ShownServerKey

    /// Thrown inside the attempt to restart the exchange from `device.pair.request` on a new connection.
    private struct Reconnect: Error {}

    func run(_ emit: (PairingClient.State) -> Void) async {
        emit(.connecting)
        let link = Link(identity: identity, configuration: configuration)
        let final: PairingClient.State?
        do {
            final = try await exchange(link, emit)
        } catch let failure as PairingFailure {
            log.info("pairing stopped: \(String(describing: failure), privacy: .public)")
            final = .failed(failure)
        } catch is CancellationError {
            final = nil  // cancelled: no final state, the stream just ends
        } catch {
            final = .failed(.local(String(describing: error)))
        }
        // Close before reporting, so an approved Mac never holds the pairing connection open beside its session.
        await link.close()
        if let final { emit(final) }
    }

    private func exchange(_ link: Link, _ emit: (PairingClient.State) -> Void) async throws -> PairingClient.State {
        while true {
            // Commit, then reveal. A drop before the code is shown starts over with fresh nonces on a pinned
            // connection; after that, only the status poll is repeated.
            let nonce = PairingCode.makeNonce()
            let commitment: Data
            do {
                commitment = try PairingCode.commitment(deviceSPKISHA256: identity.spkiSHA256, deviceNonce: nonce)
            } catch {
                throw PairingFailure.local("Couldn't prepare the pairing request: \(error)")
            }

            let request: Ws.Device.Pair.Request.Response
            let confirm: Ws.Device.Pair.Confirm.Response
            do {
                // What the server speaks, before it is asked for anything (each new connection asks again).
                if let settled = try await negotiate(link) {
                    if let mismatch = settled.mismatch { throw PairingFailure.incompatible(mismatch) }
                    emit(.negotiated(settled))
                }
                request = try await link.call { client in
                    try await client.send(
                        Ws.Device.Pair.Request.self,
                        payload: .init(
                            name: String(configuration.deviceName.prefix(64)), platform: configuration.platform,
                            appVersion: configuration.appVersion, commitment: Hex.encode(commitment),
                            approvalKey: configuration.approvalKeySPKI.map { .value($0.base64EncodedString()) },
                            scope: configuration.scope.flatMap {
                                Ws.Device.Pair.Request.Payload.Scope(rawValue: $0.rawValue)
                            }.map { .value($0) }),
                        timeout: configuration.requestTimeout)
                }
                guard let serverNonce = Hex.decode(request.nonceServer, length: PairingCode.nonceLength) else {
                    throw PairingFailure.protocolViolation("nonce_server is not 32 bytes of hex")
                }
                confirm = try await link.call { client in
                    try await client.send(
                        Ws.Device.Pair.Confirm.self,
                        payload: .init(requestID: request.requestID, nonceDevice: Hex.encode(nonce)),
                        timeout: configuration.requestTimeout)
                }
                guard confirm.state == Ws.Device.Pair.Confirm.Response.State.pending else {
                    throw PairingFailure.protocolViolation("confirm answered \(confirm.state)")
                }

                guard let serverSPKI = link.serverKey.spki else {
                    throw PairingFailure.protocolViolation("no server certificate was seen")
                }
                let code = try PairingCode(
                    serverSPKISHA256: serverSPKI, deviceSPKISHA256: identity.spkiSHA256, deviceNonce: nonce,
                    serverNonce: serverNonce)
                shown.set(serverSPKI)
                emit(.awaitingApproval(code: code))
                return try await awaitDecision(link, requestID: request.requestID, serverSPKI: serverSPKI)
            } catch is Reconnect {
                continue
            }
        }
    }

    /// `meta.hello` on the pairing connection. nil when it decided nothing (no answer in time, another refusal): the
    /// attempt goes on as with a legacy server. A drop is the link's business (it reconnects and restarts).
    private func negotiate(_ link: Link) async throws -> NodeProtocol? {
        let clientVersion = configuration.appVersion
        let timeout = configuration.requestTimeout
        let outcome: Result<HelloResponse, WsError>
        do {
            outcome = try await link.call { client in
                do throws(WsError) {
                    return .success(try await client.send(Ws.Meta.Hello.self, payload: .init(thisBuild: clientVersion),
                                                          timeout: timeout))
                } catch {
                    switch error {
                    case .disconnected, .timeout, .cancelled: throw error
                    default: return .failure(error)
                    }
                }
            }
        } catch PairingFailure.noAnswer {
            log.info("meta.hello unanswered on the pairing connection; pairing as with a legacy server")
            return nil
        }
        // A legacy server refuses every command but `device.pair.*` on a pairing-only connection with device_unknown.
        if case .failure(let error) = outcome, DeviceRefusal(error) == .deviceUnknown { return .legacy }
        return NodeProtocol.outcome(of: outcome)
    }

    private func awaitDecision(_ link: Link, requestID: String, serverSPKI: Data) async throws -> PairingClient.State {
        let clock = ContinuousClock()
        while true {
            let started = clock.now
            let (decision, status): (PairDecision, Ws.Device.Pair.Status.Response)
            do {
                (decision, status) = try await link.call(retryingAfterDrop: true) { client in
                    try await client.pairStatus(requestID: requestID, timeout: configuration.statusTimeout)
                }
            } catch PairingFailure.noAnswer {
                continue  // a held poll that outlived our timeout: ask again
            }
            switch decision {
            case .pending:
                if clock.now - started < configuration.immediateReply {
                    try await Task.sleep(for: configuration.statusPause)
                }
            case .denied:
                return .denied
            case .expired:
                return .expired
            case .approved:
                guard let nodeID = status.nodeID, !nodeID.isEmpty, let deviceID = status.deviceID else {
                    throw PairingFailure.protocolViolation("approved without node_id or device_id")
                }
                // The daemon names the key it approved; it must be the one this connection presented.
                guard deviceID.lowercased() == identity.deviceID else {
                    throw PairingFailure.protocolViolation("the server approved a different device id")
                }
                return .approved(nodeID: nodeID, nodeName: status.nodeName ?? "", deviceID: identity.deviceID,
                                 serverSPKI: serverSPKI)
            }
        }
    }

    /// The pairing connection. The first `WsClient` trusts on first use; after a drop it is replaced by one pinned
    /// to the recorded key. The `WsClient`'s own reconnects are pushed out of the way (a very long backoff), so every
    /// reconnect goes through here.
    actor Link {
        let identity: DeviceIdentity
        let configuration: PairingClient.Configuration
        nonisolated let serverKey: ServerKeyRecord
        private var client: WsClient?
        private var reconnects = 0
        private var everConnected = false

        init(identity: DeviceIdentity, configuration: PairingClient.Configuration) {
            self.identity = identity
            self.configuration = configuration
            serverKey = ServerKeyRecord(expected: configuration.expectedServerSPKI)
        }

        func close() async {
            await client?.close()
            client = nil
        }

        /// Runs `body` on the current connection, mapping refusals to `PairingFailure`. After a drop it reconnects
        /// (pinned) and either retries `body` (`retryingAfterDrop`) or throws `Reconnect` so the caller restarts.
        func call<R: Sendable>(retryingAfterDrop: Bool = false,
                               _ body: @Sendable (WsClient) async throws -> R) async throws -> R {
            while true {
                try Task.checkCancellation()
                let client = try current()
                let outcome: Result<R, WsError>
                do {
                    outcome = .success(try await body(client))
                } catch let error as WsError {
                    outcome = .failure(error)
                }
                try Task.checkCancellation()
                try checkServerKey()
                switch outcome {
                case .success(let result):
                    everConnected = true
                    return result
                case .failure(let error):
                    switch error {
                    case .disconnected:
                        try await reconnect(after: client)
                        if !retryingAfterDrop { throw Reconnect() }
                    case .timeout:
                        throw PairingFailure.noAnswer
                    case .cancelled:
                        throw CancellationError()
                    default:
                        throw PairingFailure(error)
                    }
                }
            }
        }

        private func checkServerKey() throws {
            if serverKey.changed { throw PairingFailure.serverIdentityChanged }
        }

        private func current() throws -> WsClient {
            if let client { return client }
            let record = serverKey
            let pin = record.spki
            let made = try Self.makeClient(identity: identity, configuration: configuration, pin: pin,
                                           record: record)
            client = made
            return made
        }

        private func reconnect(after failed: WsClient) async throws {
            let state = await failed.connectionState
            await failed.close()
            client = nil
            // A pinned connection that failed its handshake: not the link's server, or the server now has another key.
            if case .failed = state, serverKey.expected != nil, !everConnected {
                throw PairingFailure.unexpectedServerIdentity
            }
            if case .failed = state, serverKey.spki != nil { throw PairingFailure.serverIdentityChanged }
            // Never reached at all: report the address rather than retrying an unreachable host. (With a link's key
            // the handshake reports nothing, so only an earlier answer counts.)
            guard everConnected || (serverKey.expected == nil && serverKey.spki != nil) else {
                throw PairingFailure.unreachable(endpoint: configuration.endpoint.description)
            }
            reconnects += 1
            guard reconnects <= configuration.maxReconnects else { throw PairingFailure.connectionLost }
            try await Task.sleep(for: configuration.reconnectDelay * reconnects)
        }

        private static func makeClient(identity: DeviceIdentity, configuration: PairingClient.Configuration,
                                       pin: Data?, record: ServerKeyRecord) throws -> WsClient {
            do {
                return try WsClient(configuration: .init(
                    endpoint: configuration.endpoint,
                    security: .mutualTLS(identity: identity.secIdentity, serverSPKIPin: pin,
                                         onServerSPKI: { record.observe($0) }),
                    reconnect: ReconnectPolicy(base: .seconds(3600), cap: .seconds(3600)),
                    connectTimeout: configuration.connectTimeout))
            } catch {
                throw PairingFailure.local("Invalid node address \(configuration.endpoint.description).")
            }
        }
    }
}

extension PairingFailure {
    /// The failure a refusal on the pairing connection stands for.
    init(_ error: WsError) {
        switch DeviceRefusal(error) {
        case .noPairingWindow: self = .noPairingWindow
        case .rateLimited: self = .rateLimited
        case .conflict: self = .alreadyPaired
        case .invalid: self = .rejected
        case .deviceUnknown: self = .requestUnknown
        case nil:
            switch error {
            case .contractMismatch(let detail): self = .protocolViolation(detail)
            case .timeout: self = .noAnswer
            case .disconnected: self = .connectionLost
            default: self = .server(error.message)
            }
        }
    }
}
