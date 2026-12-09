public import Foundation
public import VHContract
public import VHTransport

/// One opaque copy offer or link on one node (`mirror.opaque.list` row, `OpaqueMirrorLink`): a vault offered to a
/// linked server, which holds it as ciphertext only. Side core on the server that owns the vault's keys, host on the
/// server that holds the copy. A side or state this build doesn't know (a newer daemon) stays `.other` and offers no
/// action; every value the server didn't send stays nil.
public struct OpaqueCopy: Identifiable, Hashable, Sendable {
    public enum Side: Hashable, Sendable {
        case core, host
        case other(String)

        public init(_ raw: String) {
            switch raw {
            case "core": self = .core
            case "host": self = .host
            default: self = .other(raw)
            }
        }
    }

    public enum State: Hashable, Sendable {
        case offered, pending, linked, ending, ended, removed, declined, cancelled, expired, failed
        case other(String)

        public init(_ raw: String) {
            switch raw {
            case "offered": self = .offered
            case "pending": self = .pending
            case "linked": self = .linked
            case "ending": self = .ending
            case "ended": self = .ended
            case "removed": self = .removed
            case "declined": self = .declined
            case "cancelled": self = .cancelled
            case "expired": self = .expired
            case "failed": self = .failed
            default: self = .other(raw)
            }
        }
    }

    /// How publishing to an accepted copy goes (the core's rows only; `OpaqueCopyPublish`).
    public struct Publish: Hashable, Sendable {
        public enum State: Hashable, Sendable {
            case never, publishing, current, behind, failed
            case other(String)

            public init(_ raw: String) {
                switch raw {
                case "never": self = .never
                case "publishing": self = .publishing
                case "current": self = .current
                case "behind": self = .behind
                case "failed": self = .failed
                default: self = .other(raw)
                }
            }
        }

        public var state: State
        public var reason: String?
        public var detail: String?
        /// The last manifest generation the copy holds.
        public var generation: Int64?
        /// The vault's newest manifest generation.
        public var chainGeneration: Int64?
        public var publishedAt: Int64?
        public var objectsSent: Int64
        public var bytesSent: Int64
        /// The newest generation on the copy that isn't restorable in full; nil when every one is.
        public var incompleteThrough: Int64?
        /// A busy copy is not asked again before this.
        public var notBefore: Int64?
        public var nextAttemptAt: Int64?
        /// Failed attempts in a row.
        public var attempts: Int64

        public init(state: State, reason: String? = nil, detail: String? = nil, generation: Int64? = nil,
                    chainGeneration: Int64? = nil, publishedAt: Int64? = nil, objectsSent: Int64 = 0,
                    bytesSent: Int64 = 0, incompleteThrough: Int64? = nil, notBefore: Int64? = nil,
                    nextAttemptAt: Int64? = nil, attempts: Int64 = 0) {
            self.state = state
            self.reason = reason
            self.detail = detail
            self.generation = generation
            self.chainGeneration = chainGeneration
            self.publishedAt = publishedAt
            self.objectsSent = objectsSent
            self.bytesSent = bytesSent
            self.incompleteThrough = incompleteThrough
            self.notBefore = notBefore
            self.nextAttemptAt = nextAttemptAt
            self.attempts = attempts
        }

        public init(_ wire: WsModel.OpaqueCopyPublish) {
            self.init(state: State(wire.state), reason: wire.reason, detail: wire.detail, generation: wire.generation,
                      chainGeneration: wire.chainGeneration, publishedAt: wire.publishedAt,
                      objectsSent: wire.objectsSent, bytesSent: wire.bytesSent,
                      incompleteThrough: wire.incompleteThrough, notBefore: wire.notBefore,
                      nextAttemptAt: wire.nextAttemptAt, attempts: wire.attempts)
        }
    }

    /// The row's number on this node (what every `mirror.opaque.*` action names).
    public var id: Int64
    public var side: Side
    public var state: State
    public var peerID: Int64
    /// The linked server's name; nil when the server didn't send its row.
    public var peerName: String?
    /// core: the vault offered; host: the opaque vault made on accept. nil once it is gone (or before accepting).
    public var vaultID: Int64?
    public var displayName: String
    public var sizeBytes: Int64
    public var retention: Int64
    public var ownerKeyFingerprint: String
    /// The other server was told this state.
    public var told: Bool
    /// When an offer nobody answered expires.
    public var expiresAt: Int64?
    /// The owner's choice when it ended the copy.
    public var removeCopy: Bool?
    public var publish: Publish?

    public init(id: Int64, side: Side, state: State, peerID: Int64 = 0, peerName: String? = nil, vaultID: Int64? = nil,
                displayName: String, sizeBytes: Int64 = 0, retention: Int64 = 5, ownerKeyFingerprint: String = "",
                told: Bool = true, expiresAt: Int64? = nil, removeCopy: Bool? = nil, publish: Publish? = nil) {
        self.id = id
        self.side = side
        self.state = state
        self.peerID = peerID
        self.peerName = peerName
        self.vaultID = vaultID
        self.displayName = displayName
        self.sizeBytes = sizeBytes
        self.retention = retention
        self.ownerKeyFingerprint = ownerKeyFingerprint
        self.told = told
        self.expiresAt = expiresAt
        self.removeCopy = removeCopy
        self.publish = publish
    }

    public init(_ wire: WsModel.OpaqueMirrorLink) {
        self.init(id: wire.id, side: Side(wire.side), state: State(wire.state), peerID: wire.peerID,
                  peerName: wire.peer?.name, vaultID: wire.vaultID, displayName: wire.displayName,
                  sizeBytes: wire.sizeBytes, retention: wire.retention, ownerKeyFingerprint: wire.ownerKeyFingerprint,
                  told: wire.told, expiresAt: wire.expiresAt > 0 ? wire.expiresAt : nil, removeCopy: wire.removeCopy,
                  publish: wire.publish.map(Publish.init))
    }
}

/// The rules of opaque copies, as the web console's `opaque/model.ts` and `links.ts` hold them (server main after
/// #554 slice H): what a row's side and state read as, which rows are listed, which action a row offers, which vaults
/// and servers an offer may name and why one can't, the payloads, and the console's sentence for each typed refusal.
/// The server checks every one again and refuses with its own code.
public enum OpaqueCopies {
    /// Every read an opaque copy change can make stale (the console's OPAQUE_READS), as command prefixes.
    public static let invalidating = ["mirror.opaque", "vault.opaque"]

    /// The peer.hello feature a linked server names when it can hold an opaque copy (peer::kFeatureOpaqueCopy).
    public static let feature = "opaque_copy"

    // MARK: Support

    /// Whether this node has opaque copies: from its `meta.hello` command list; unknown on a legacy node, where the
    /// read is tried and an unknown command reads as no.
    public static func supported(_ support: ProtocolSupport) -> Bool { support != .no }

    // MARK: Rows

    /// The rows the page lists, newest first: open ones (offered, pending, linked, ending) and the copies this server
    /// keeps for an operator to remove (ended on the host's side); other finished ones stay in `vh mirror opaque list`.
    public static func open(_ rows: [OpaqueCopy]) -> [OpaqueCopy] {
        rows.filter { row in
            switch row.state {
            case .offered, .pending, .linked, .ending: true
            case .ended: row.side == .host
            default: false
            }
        }
        .sorted { $0.id > $1.id }
    }

    /// The offers linked servers made this server that wait for an answer (listed in their own panel).
    public static func waitingHere(_ rows: [OpaqueCopy]) -> [OpaqueCopy] {
        open(rows).filter { action(for: $0) == .answer }
    }

    /// Every other listed row: this server's offers and copies, and the copies it holds.
    public static func others(_ rows: [OpaqueCopy]) -> [OpaqueCopy] {
        open(rows).filter { action(for: $0) != .answer }
    }

    public static func serverName(_ row: OpaqueCopy) -> String {
        guard let name = row.peerName, !name.isEmpty else { return OpaqueMirrorCopy.unnamedServer }
        return name
    }

    /// Who holds what, from this server's side: "offered to vps", "held by vps", "offered by core", "held here for core".
    public static func sideSentence(_ row: OpaqueCopy) -> String {
        let server = serverName(row)
        if row.side == .core {
            return row.state == .linked || row.state == .ending
                ? OpaqueMirrorCopy.heldBy(server) : OpaqueMirrorCopy.offeredTo(server)
        }
        return row.state == .linked || row.state == .ended
            ? OpaqueMirrorCopy.heldFor(server) : OpaqueMirrorCopy.offeredBy(server)
    }

    /// The row's state in the console's words; a state this build doesn't know reads as itself, never as healthy.
    public static func stateText(_ state: OpaqueCopy.State) -> (label: String, tone: MirrorTone) {
        switch state {
        case .offered: (OpaqueMirrorCopy.stateOffered, .info)
        case .pending: (OpaqueMirrorCopy.statePending, .warn)
        case .linked: (OpaqueMirrorCopy.stateLinked, .ok)
        case .declined: (OpaqueMirrorCopy.stateDeclined, .neutral)
        case .cancelled: (OpaqueMirrorCopy.stateCancelled, .neutral)
        case .expired: (OpaqueMirrorCopy.stateExpired, .neutral)
        case .failed: (OpaqueMirrorCopy.stateFailed, .danger)
        case .ending: (OpaqueMirrorCopy.stateEnding, .info)
        case .ended: (OpaqueMirrorCopy.stateEnded, .neutral)
        case .removed: (OpaqueMirrorCopy.stateRemoved, .neutral)
        case .other(let raw): (raw, .unknown)
        }
    }

    /// The state badge's text: the state, and "not told yet" while the other server hasn't heard of it.
    public static func stateLabel(_ row: OpaqueCopy) -> String {
        let label = stateText(row.state).label
        return row.told ? label : "\(label) · \(OpaqueMirrorCopy.notToldYet)"
    }

    /// The sentence under a row that is ending (the core's) or kept after its link ended (the host's); nil otherwise.
    public static func endNote(_ row: OpaqueCopy) -> String? {
        if row.state == .ending { return OpaqueMirrorCopy.endingNote(removing: row.removeCopy == true) }
        if row.side == .host, row.state == .ended { return OpaqueMirrorCopy.keptNote }
        return nil
    }

    // MARK: Publishing

    /// How publishing goes, on the core of an accepted copy only (nil on the host and for an offer not accepted).
    public static func publish(of row: OpaqueCopy) -> OpaqueCopy.Publish? {
        row.side == .core && row.state == .linked ? row.publish : nil
    }

    public static func publishText(_ state: OpaqueCopy.Publish.State) -> (label: String, tone: MirrorTone) {
        switch state {
        case .never: (OpaqueMirrorCopy.publishNever, .neutral)
        case .publishing: (OpaqueMirrorCopy.publishPublishing, .info)
        case .current: (OpaqueMirrorCopy.publishCurrent, .ok)
        case .behind: (OpaqueMirrorCopy.publishBehind, .warn)
        case .failed: (OpaqueMirrorCopy.publishFailed, .danger)
        case .other(let raw): (raw, .unknown)
        }
    }

    static let reasonText: [String: String] = [
        "host_busy": OpaqueMirrorCopy.reasonHostBusy,
        "peer_link_down": OpaqueMirrorCopy.reasonLinkDown,
        "host_unreachable": OpaqueMirrorCopy.reasonUnreachable,
        "nothing_published": OpaqueMirrorCopy.reasonNothing,
        "content_changed": OpaqueMirrorCopy.reasonContentChanged,
        "generation_refused": OpaqueMirrorCopy.reasonGenerationRefused,
        "publish_error": OpaqueMirrorCopy.reasonPublishError,
        "host_copy_missing": OpaqueMirrorCopy.reasonCopyMissing,
        "peer_revoked": OpaqueMirrorCopy.reasonPeerRevoked,
        "host_chain_rolled_back": OpaqueMirrorCopy.reasonRolledBack,
        "host_chain_diverged": OpaqueMirrorCopy.reasonDiverged,
    ]

    /// The sentence after the publish state: a known reason in words, any other as its code.
    public static func reason(_ publish: OpaqueCopy.Publish) -> String? {
        guard let code = publish.reason, !code.isEmpty else { return nil }
        return reasonText[code] ?? code
    }

    /// The publish badge's text: the state, then its reason.
    public static func publishLabel(_ publish: OpaqueCopy.Publish) -> String {
        let label = publishText(publish.state).label
        return reason(publish).map { "\(label) · \($0)" } ?? label
    }

    /// What the copy can't restore in full; nil when every generation it keeps was sent whole.
    public static func incompleteNote(_ publish: OpaqueCopy.Publish) -> String? {
        guard let through = publish.incompleteThrough else { return nil }
        if let generation = publish.generation, generation <= through { return OpaqueMirrorCopy.incompleteAll(through) }
        return OpaqueMirrorCopy.incompleteFrom(through)
    }

    /// When the publisher tries a copy that is behind again; nil when nothing is scheduled.
    public static func nextAttempt(_ publish: OpaqueCopy.Publish) -> Int64? {
        publish.state == .behind ? publish.nextAttemptAt : nil
    }

    /// The last error of a copy that is behind or failed.
    public static func lastError(_ publish: OpaqueCopy.Publish) -> String? {
        guard publish.state == .behind || publish.state == .failed, let detail = publish.detail, !detail.isEmpty
        else { return nil }
        return OpaqueMirrorCopy.lastError(detail)
    }

    /// A failed copy is never retried on its own: it waits for a person's Sync now.
    public static func waitsOnPerson(_ publish: OpaqueCopy.Publish) -> Bool { publish.state == .failed }

    /// Whether anything on the page is publishing right now (the page then reads it again sooner).
    public static func anyPublishing(_ rows: [OpaqueCopy]) -> Bool {
        rows.contains { publish(of: $0)?.state == .publishing }
    }

    // MARK: Actions

    /// What a person here can do with a row: answer an offer made to this server, cancel one this server made that
    /// the other hasn't accepted, publish to an accepted copy this server owns the keys of (and end it: ``mayEnd``),
    /// or remove a copy this server holds (linked, or kept after its link ended).
    public enum Action: Hashable, Sendable {
        case answer, cancel, sync, remove
    }

    public static func action(for row: OpaqueCopy) -> Action? {
        switch (row.side, row.state) {
        case (.host, .pending): .answer
        case (.core, .offered): .cancel
        case (.core, .linked): .sync
        case (.host, .linked), (.host, .ended): .remove
        default: nil
        }
    }

    /// An accepted copy this server owns the keys of can be ended, whatever its publish state and whether or not its
    /// vault still exists.
    public static func mayEnd(_ row: OpaqueCopy) -> Bool { row.side == .core && row.state == .linked }

    /// Sync now is pointless while a publish already runs.
    public static func maySyncNow(_ row: OpaqueCopy) -> Bool {
        action(for: row) == .sync && publish(of: row)?.state != .publishing
    }

    /// What ending does to the other server's copy: the person's choice, never a default.
    public enum EndChoice: Hashable, Sendable {
        case remove, keep
    }

    public static func acceptPayload(_ row: OpaqueCopy) -> Ws.Mirror.Opaque.Accept.Payload { .init(link: .integer(row.id)) }
    public static func declinePayload(_ row: OpaqueCopy) -> Ws.Mirror.Opaque.Decline.Payload { .init(link: .integer(row.id)) }
    public static func cancelPayload(_ row: OpaqueCopy) -> Ws.Mirror.Opaque.Cancel.Payload { .init(link: .integer(row.id)) }
    public static func syncPayload(_ row: OpaqueCopy) -> Ws.Mirror.Opaque.Sync.Payload { .init(link: .integer(row.id)) }
    public static func removePayload(_ row: OpaqueCopy) -> Ws.Mirror.Opaque.Remove.Payload { .init(link: .integer(row.id)) }

    public static func endPayload(_ row: OpaqueCopy, _ choice: EndChoice) -> Ws.Mirror.Opaque.End.Payload {
        .init(link: .integer(row.id), removeCopy: choice == .remove)
    }

    // MARK: Offering a vault

    /// What an offer needs to know of a linked server (`peer.list`): its link and whether its hello names the feature.
    public struct OfferPeer: Identifiable, Hashable, Sendable {
        public var id: Int64
        public var name: String
        public var revoked: Bool
        public var connected: Bool
        /// The hello's features; nil while unknown (it is known only while connected).
        public var features: [String]?

        public init(id: Int64, name: String, revoked: Bool = false, connected: Bool = true,
                    features: [String]? = [OpaqueCopies.feature]) {
            self.id = id
            self.name = name
            self.revoked = revoked
            self.connected = connected
            self.features = features
        }

        public init(_ wire: Ws.Peer.List.Response.Peer) {
            self.init(id: wire.id, name: wire.name, revoked: wire.revoked, connected: wire.health.connected,
                      features: wire.health.features)
        }

        public var label: String { name.isEmpty ? OpaqueMirrorCopy.unnamedServer : name }
    }

    /// Vaults this server may offer: its own, never a copy of another server's vault held here (a mirror, an orphaned
    /// copy, or one whose mirror is starting from the other side). The server checks the rest.
    public static func offerable<V>(_ vaults: [V], id: (V) -> Int64, mirrored: [MirroredVault]) -> [V] {
        let notOurs = Set(mirrored.filter { m in
            m.role == .mirror || m.role == .orphaned || (m.role == .starting && m.start?.side == "mirror")
        }.map(\.vaultID))
        return vaults.filter { !notOurs.contains(id($0)) }
    }

    /// Why a linked server can't be offered a vault now, from what the page already holds (no extra read).
    public enum Unavailable: Hashable, Sendable, CaseIterable {
        case revoked, linkDown, noFeature, holds

        public var sentence: String {
            switch self {
            case .revoked: OpaqueMirrorCopy.whyRevoked
            case .linkDown: OpaqueMirrorCopy.whyLinkDown
            case .noFeature: OpaqueMirrorCopy.whyNoFeature
            case .holds: OpaqueMirrorCopy.whyHolds
            }
        }
    }

    /// Revoked, link down (a hello's features are known only while connected), a version whose hello doesn't name the
    /// feature, or it holds the chosen vault already (an open core row, a keyed mirror or a start). nil: offerable.
    public static func whyUnavailable(_ peer: OfferPeer, vaultID: Int64?, rows: [OpaqueCopy],
                                      mirrored: [MirroredVault]) -> Unavailable? {
        if peer.revoked { return .revoked }
        if !peer.connected { return .linkDown }
        if !(peer.features ?? []).contains(feature) { return .noFeature }
        guard let vaultID else { return nil }
        let held = rows.contains { row in
            row.side == .core && row.vaultID == vaultID && row.peerID == peer.id
                && (row.state == .offered || row.state == .linked || row.state == .ending)
        }
        if held { return .holds }
        let mirroredThere = mirrored.contains { m in
            m.vaultID == vaultID
                && ((m.role == .core && m.peer?.id == peer.id) || (m.role == .starting && m.start?.peerID == peer.id))
        }
        return mirroredThere ? .holds : nil
    }

    /// The optional retention: blank is the server's default (nil); otherwise a whole number from 1 to 1000.
    public enum Retention: Hashable, Sendable {
        case serverDefault
        case value(Int64)
        case invalid

        public var isValid: Bool { self != .invalid }

        public var number: Int64? {
            if case .value(let n) = self { return n }
            return nil
        }
    }

    public static func retention(_ text: String) -> Retention {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .serverDefault }
        guard (1 ... 4).contains(t.count), t.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int64(t),
              (1 ... 1000).contains(n)
        else { return .invalid }
        return .value(n)
    }

    /// The offer to send, once a vault and an available linked server are chosen and the retention reads; nil until
    /// then (nothing is preselected).
    public static func offerPayload(vaultID: Int64?, peer: OfferPeer?, retention: Retention, rows: [OpaqueCopy],
                                    mirrored: [MirroredVault]) -> Ws.Mirror.Opaque.Offer.Payload? {
        guard let vaultID, vaultID > 0, let peer, retention.isValid,
              whyUnavailable(peer, vaultID: vaultID, rows: rows, mirrored: mirrored) == nil
        else { return nil }
        return .init(vaultID: vaultID, peer: String(peer.id), retention: retention.number)
    }

    // MARK: Refusals

    /// A typed refusal in the console's words, or nil to show the server's own sentence. An offer not accepted yet is
    /// cancelled on the key owner's side and declined on the holding side.
    public static func refusalSentence(_ code: String?, side: OpaqueCopy.Side = .core) -> String? {
        guard let code, !code.isEmpty else { return nil }
        if code == "opaque_offer_open", side == .host { return OpaqueMirrorCopy.refusedOfferOpenHere }
        return OpaqueMirrorCopy.refused[code]
    }

    /// The same for a refusal as it came: only a typed refusal has the console's words (a step-up, a denial or a lost
    /// connection keeps the app's usual sentence).
    public static func refusalSentence(_ error: WsError, side: OpaqueCopy.Side = .core) -> String? {
        guard case .refused(let code, _) = error else { return nil }
        return refusalSentence(code, side: side)
    }
}
