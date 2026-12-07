public import Foundation
public import VHCore
public import VHIdentity
public import VHTransport
import VHContract

/// What a node says about this Mac's key, asked on a connection pinned to a ``PairingAttempt``'s server key.
public enum KeyStanding: Hashable, Sendable {
    /// The connection is a Device session (`device.server.identity` answered): the owner approved this key.
    /// `serverNodeID`: the node's install id when it told (`device.endpoints`).
    case live(serverNodeID: String?)
    /// `device_unknown`: the key is unknown or revoked (the daemon doesn't say which, design/pairing.md §2).
    case notADevice
    /// The server at the address presents another key than the one the code was computed with.
    case serverKeyDiffers
    /// Nothing answered.
    case unreachable(endpoint: String)
    /// Anything else (a TLS failure, no answer in time, another refusal): nothing can be concluded.
    case undecided(String)

    /// Classifies a probe: the pinned handshake's outcome, then (after `.ok`) the reply to `device.server.identity`.
    public static func classify(handshake: EndpointProbeResult.Outcome, reply: Result<String, WsError>?,
                                pin: Data, endpoint: NodeEndpoint) -> KeyStanding {
        switch handshake {
        case .identityMismatch:
            return .serverKeyDiffers
        case .refused, .timeout, .unresolved:
            return .unreachable(endpoint: endpoint.description)
        case .tlsError(let text):
            return .undecided(text)
        case .ok:
            break
        }
        switch reply {
        case .success(let spki):
            // The pin passed the handshake; a server naming another key as its own isn't one to trust.
            return Hex.decode(spki, length: 32) == pin ? .live(serverNodeID: nil) : .serverKeyDiffers
        case .failure(let error):
            if DeviceRefusal(error) == .deviceUnknown { return .notADevice }
            // A pairing-only connection answers every other command with device_unknown, so only a Device session
            // can say it doesn't know the command (a daemon older than device.server.identity).
            if error.isUnknownCommand { return .live(serverNodeID: nil) }
            if case .disconnected = error { return .unreachable(endpoint: endpoint.description) }
            return .undecided(error.message)
        case nil:
            return .undecided("no reply")
        }
    }
}

/// Asks a node whether this Mac's key is a device there (``NodeKeyProbe`` for real, a fake in tests).
public protocol KeyStandingProbing: Sendable {
    func standing(of identity: DeviceIdentity, at endpoint: NodeEndpoint, pinnedTo spki: Data) async -> KeyStanding
}

/// After a pairing that the app didn't live to finish (it crashed or quit with the code on screen, and the owner
/// approved later), or a key the node already knows (`conflict` on `device.pair.request`), decides how to go on
/// without the person removing the node (design/pairing.md §3, "Interrupted pairing").
///
/// - A key the node accepts as a device, on a connection pinned to the server key the shown code was computed with
///   (``PairingAttempt``), finishes pairing: the person's code comparison vouched for that key, exactly as when the
///   approval arrives in time. No other server key is ever trusted this way.
/// - A key the node knows but won't accept (revoked: `conflict`, then `device_unknown`) can never be approved again
///   (§6), and so can a known key with no recorded attempt or another server key at the address: none of them can be
///   pinned without a new code comparison. A new key is made and paired, once.
/// - A key that may still work is never deleted: an unreachable node or an answer that decides nothing stops with the
///   key and the attempt kept, and Try Again asks again.
public enum PairingRecovery {
    public enum Step: Hashable, Sendable {
        /// Ask the node about this key, pinned to the attempt's server key.
        case probe(PairingAttempt)
        /// Record the node paired with the attempt's server key and this key.
        case finish(PairingAttempt, serverNodeID: String?)
        /// Run the pairing exchange (code, approval): with this Mac's key for the node, or a new one.
        case pair(newKey: Bool)
        /// Stop and show this; nothing is deleted.
        case stop(PairingFailure)
    }

    /// How a pairing exchange ended, as far as recovery cares.
    public enum PairResult: Hashable, Sendable {
        /// `conflict`: the node knows this key.
        case refusedAsKnown
        /// Any other end (approved, denied, expired, another failure): the exchange reported it.
        case ended
    }

    /// The first step for a node that isn't paired. `attempt`: the node's recorded attempt; `deviceID`: this Mac's
    /// key for the node, if it has one. An attempt recorded for another key (since replaced) says nothing.
    public static func first(attempt: PairingAttempt?, deviceID: String?) -> Step {
        if let attempt, let deviceID, attempt.deviceID == deviceID { return .probe(attempt) }
        return .pair(newKey: false)
    }

    /// After a probe. `refusedAsKnown`: the node already answered `conflict` for this key.
    public static func after(_ standing: KeyStanding, attempt: PairingAttempt, refusedAsKnown: Bool) -> Step {
        switch standing {
        case .live(let serverNodeID):
            return .finish(attempt, serverNodeID: serverNodeID)
        case .notADevice, .serverKeyDiffers:
            // Known and not a device: revoked. Unknown: the request was lost, so pair again with the same key (a new
            // request replaces the old one). Another server key: only a new code comparison can pin it.
            return .pair(newKey: refusedAsKnown)
        case .unreachable(let endpoint):
            // Before the exchange, pairing reports an unreachable node in its own words.
            return refusedAsKnown ? .stop(.unreachable(endpoint: endpoint)) : .pair(newKey: false)
        case .undecided(let text):
            return refusedAsKnown ? .stop(.server(text)) : .pair(newKey: false)
        }
    }

    /// After `conflict` on `device.pair.request`. `probed`: what a probe of this key already found in this run;
    /// `keyIsNew`: the key was made for this run (a fresh key can't be known, so nothing more is tried).
    public static func afterConflict(attempt: PairingAttempt?, deviceID: String, probed: KeyStanding?,
                                     keyIsNew: Bool) -> Step {
        if keyIsNew { return .stop(.alreadyPaired) }
        guard let attempt, attempt.deviceID == deviceID else { return .pair(newKey: true) }
        guard let probed else { return .probe(attempt) }
        return after(probed, attempt: attempt, refusedAsKnown: true)
    }

    /// Runs the steps from ``first(attempt:deviceID:)`` to the end. The closures do the work: `probe` asks the node,
    /// `finish` records the pairing, `pair` runs one exchange (making a new key first when asked) and reports how it
    /// ended, `stop` shows a failure. `startWithNewKey`: the node was paired or revoked, so pairing again uses a new
    /// key from the start (§6). It runs on the caller's actor, where the closures run too.
    public static func run(attempt: PairingAttempt?, deviceID: String?, startWithNewKey: Bool,
                           probe: (PairingAttempt) async -> KeyStanding,
                           finish: (PairingAttempt, String?) async -> Void,
                           pair: (_ newKey: Bool) async -> (PairResult, deviceID: String?),
                           stop: (PairingFailure) async -> Void,
                           isolation: isolated (any Actor)? = #isolation) async {
        var step = startWithNewKey ? .pair(newKey: true) : first(attempt: attempt, deviceID: deviceID)
        var probed: KeyStanding?
        var refusedAsKnown = false
        var keyIsNew = false
        var current = deviceID
        // At most: probe, pair, probe-less conflict decision, pair with a new key, conflict → stop.
        for _ in 0..<6 {
            if Task.isCancelled { return }
            switch step {
            case .probe(let recorded):
                let standing = await probe(recorded)
                probed = standing
                step = after(standing, attempt: recorded, refusedAsKnown: refusedAsKnown)
            case .finish(let recorded, let serverNodeID):
                await finish(recorded, serverNodeID)
                return
            case .pair(let newKey):
                keyIsNew = keyIsNew || newKey
                let (result, used) = await pair(newKey)
                current = used ?? current
                guard result == .refusedAsKnown, let current else { return }
                refusedAsKnown = true
                step = afterConflict(attempt: attempt, deviceID: current, probed: probed, keyIsNew: keyIsNew)
            case .stop(let failure):
                await stop(failure)
                return
            }
        }
        await stop(.alreadyPaired)
    }
}

/// The real ``KeyStandingProbing``: a TLS handshake pinned to the attempt's server key with this Mac's key, then
/// `device.server.identity` on a connection pinned the same way (a Device-session command: a pairing-only connection
/// answers `device_unknown`), and `device.endpoints` for the node's install id when it is a device. Nothing is sent to
/// any other server key.
public struct NodeKeyProbe: KeyStandingProbing {
    public var timeout: Duration = .seconds(8)

    public init() {}

    public func standing(of identity: DeviceIdentity, at endpoint: NodeEndpoint, pinnedTo spki: Data) async
        -> KeyStanding
    {
        let handshake = await TLSEndpointProber(identity: identity.secIdentity, pins: [spki])
            .probe(endpoint, timeout: timeout)
        guard handshake.outcome == .ok else {
            return KeyStanding.classify(handshake: handshake.outcome, reply: nil, pin: spki, endpoint: endpoint)
        }
        let client: WsClient
        do {
            client = try WsClient(configuration: .init(
                endpoint: endpoint,
                security: .mutualTLS(identity: identity.secIdentity, serverSPKIPin: spki, onServerSPKI: { _ in }),
                reconnect: ReconnectPolicy(base: .seconds(3600), cap: .seconds(3600)),
                connectTimeout: timeout))
        } catch {
            return .undecided("Invalid node address \(endpoint.description).")
        }
        let reply: Result<String, WsError>
        do throws(WsError) {
            reply = .success(try await client.send(ServerIdentityAnnouncement.self, payload: WsNoPayload(),
                                                   timeout: timeout).spkiSHA256)
        } catch {
            reply = .failure(error)
        }
        var standing = KeyStanding.classify(handshake: .ok, reply: reply, pin: spki, endpoint: endpoint)
        if case .live = standing,
           let advertised = try? await WsEndpointAdvertisementSource().advertisement(on: client, timeout: timeout) {
            standing = .live(serverNodeID: advertised.nodeID)
        }
        await client.close()
        return standing
    }
}
