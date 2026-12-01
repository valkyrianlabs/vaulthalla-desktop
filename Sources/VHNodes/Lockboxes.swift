public import Foundation
public import VHContract
public import VHCore
public import VHTransport

/// A lockbox's state (the server's design/core/lockbox.md: `open` → `sealed` → `collected`, side exits `revoked`,
/// `expired`, `lost`), with a newer daemon's word kept.
public enum LockboxState: Sendable, Hashable {
    /// The link works; nothing sealed yet.
    case open
    /// The client sealed an answer; the node holds the envelope in memory until purge, revoke or retention.
    case sealed
    case collected
    case revoked
    case expired
    /// The node restarted while it held the envelope: the answer is gone, ask again.
    case lost
    case other(String)

    public init(_ raw: String) {
        typealias S = WsModel.Lockbox.State
        switch raw {
        case S.open: self = .open
        case S.sealed: self = .sealed
        case S.collected: self = .collected
        case S.revoked: self = .revoked
        case S.expired: self = .expired
        case S.lost: self = .lost
        default: self = .other(raw)
        }
    }

    public var rawValue: String {
        switch self {
        case .open: "open"
        case .sealed: "sealed"
        case .collected: "collected"
        case .revoked: "revoked"
        case .expired: "expired"
        case .lost: "lost"
        case .other(let raw): raw
        }
    }

    /// Nothing can be sealed or collected any more. A word this build doesn't know is not terminal: its key stays.
    public var isTerminal: Bool {
        switch self {
        case .collected, .revoked, .expired, .lost: true
        case .open, .sealed, .other: false
        }
    }
}

extension WsModel.Lockbox {
    public var lockboxState: LockboxState { LockboxState(state) }
}

/// One `lockbox.changed` push (`{"command": "lockbox.changed", "data": {lockbox_id, state}}`, no requestId): a
/// lockbox of the session's account changed state. The node sends it to every signed-in session of the owner,
/// device sessions included, with no subscription.
public struct LockboxChange: Sendable, Hashable {
    /// The unsolicited frame's command.
    public static let command = "lockbox.changed"

    public var lockboxID: String
    public var state: LockboxState

    public init(lockboxID: String, state: LockboxState) {
        self.lockboxID = lockboxID
        self.state = state
    }

    /// The event in an unsolicited frame; nil for any other frame, or one without an id and a state.
    public init?(_ message: UnsolicitedMessage) {
        guard message.command == Self.command, message.requestId == nil, let data = message.data,
              let id = data["lockbox_id"]?.stringValue, !id.isEmpty, let state = data["state"]?.stringValue
        else { return nil }
        self.init(lockboxID: id, state: LockboxState(state))
    }
}

/// A sealed envelope as `lockbox.collect` returned it: the lockbox, and the LBX1 bytes lifted out of the answer
/// frame straight into `SecretBytes`.
public struct CollectedLockbox: Sendable {
    public let lockbox: WsModel.Lockbox
    public let envelope: SecretBytes
}

/// The `lockbox.*` management commands on one node (the server's design/core/lockbox.md, "Commands"), for this
/// Mac's device session. Every call needs the node's `lockbox.v1` capability and is refused unsent without it
/// (`WsError.unknownCommand`): Desktop offers Lockbox only where the node announced it. `collect` goes through
/// `NodeTransport.sendSensitive`, so the envelope never passes through a `Codable` string.
public struct Lockboxes: Sendable {
    public let transport: any NodeTransport

    public init(_ transport: any NodeTransport) {
        self.transport = transport
    }

    /// The refusal for a node without `lockbox.v1`.
    public static let unavailable = WsError.unknownCommand("This node doesn't offer Lockbox (it needs Vaulthalla 1.30 "
        + "or newer, with lockbox.v1).")

    /// Whether the node announced `lockbox.v1`. A legacy node, or one whose hello hasn't answered, counts as no.
    public func isAvailable() async -> Bool {
        await transport.capabilitySupport(.lockbox) == .yes
    }

    private func requireAvailable() async throws(WsError) {
        guard await isAvailable() else { throw Self.unavailable }
    }

    /// `lockbox.create` with this Mac as the opener (`device`): `template` is the exact text to store, `keySHA256Hex`
    /// the SHA-256 of the 65-byte recipient key. The answer carries the plaintext token, once.
    public func create(template: String, keySHA256Hex: String, expiresInSeconds: Int64? = nil)
        async throws(WsError) -> Ws.Lockbox.Create.Response
    {
        try await requireAvailable()
        return try await transport.send(Ws.Lockbox.Create.self, payload: .init(
            template: template, opener: .init(kind: .device, keySha256: keySHA256Hex),
            expiresInSeconds: expiresInSeconds.map { .value($0) }))
    }

    /// The account's lockboxes, metadata only (no template).
    public func list(scope: Ws.Lockbox.List.Payload.Scope? = nil) async throws(WsError) -> [WsModel.Lockbox] {
        try await requireAvailable()
        return try await transport.send(Ws.Lockbox.List.self, payload: .init(scope: scope)).lockboxes
    }

    /// One lockbox, with its template as the node stores it.
    public func get(id: String) async throws(WsError) -> WsModel.Lockbox {
        try await requireAvailable()
        return try await transport.send(Ws.Lockbox.Get.self, payload: .init(id: id)).lockbox
    }

    /// The sealed envelope. The node keeps it until `purge`; refusals: `lockbox_not_sealed`, `lockbox_lost`,
    /// `not_found`, `denied` (not the opener).
    public func collect(id: String) async throws(WsError) -> CollectedLockbox {
        try await requireAvailable()
        let command = WsCommand.lockboxCollect
        let writer = SecretJSONWriter(capacity: 96)
        writer.beginObject()
        writer.field("id", id)
        writer.endObject()
        let frame = try await transport.sendSensitive(command, payload: writer.finish())
        let lifted: SecretJSON.Lifted
        do {
            lifted = try frame.withUnsafeBytes { raw throws(SecretJSON.Failure) in
                try SecretJSON.lift(raw, members: ["envelope"])
            }
        } catch {
            throw .contractMismatch("\(command.rawValue): the envelope isn't base64")
        }
        let answer = try WsClient.decodeAnswer(Ws.Lockbox.Collect.Response.self, frame: lifted.redacted,
                                               command: command.rawValue)
        guard let envelope = lifted.secret(for: answer.envelope) else {
            throw .contractMismatch("\(command.rawValue): the envelope is missing")
        }
        return CollectedLockbox(lockbox: answer.lockbox, envelope: envelope)
    }

    /// `sealed → collected`; the node wipes its copy.
    public func purge(id: String) async throws(WsError) -> WsModel.Lockbox {
        try await requireAvailable()
        return try await transport.send(Ws.Lockbox.Purge.self, payload: .init(id: id)).lockbox
    }

    /// `open` or `sealed` → `revoked`; the node wipes any envelope.
    public func revoke(id: String) async throws(WsError) -> WsModel.Lockbox {
        try await requireAvailable()
        return try await transport.send(Ws.Lockbox.Revoke.self, payload: .init(id: id)).lockbox
    }

    /// Removes a lockbox in a terminal state (`lockbox_not_terminal` otherwise).
    public func delete(id: String) async throws(WsError) {
        try await requireAvailable()
        _ = try await transport.send(Ws.Lockbox.Delete.self, payload: .init(id: id))
    }

    /// The web console's origin for the client's link: `email.base_url`, as for share links. Only super admins may
    /// read the settings; for anyone else (or on any failure) it is nil and the caller has only the link's path.
    public func linkOrigin() async -> URL? {
        guard let settings = try? await transport.send(Ws.Settings.Get.self, payload: WsNoPayload()),
              let base = settings.settings.email.baseURL, !base.isEmpty
        else { return nil }
        return URL(string: base)
    }
}
