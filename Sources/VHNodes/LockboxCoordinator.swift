import CryptoTokenKit
public import Foundation
import LocalAuthentication
import Security
public import VHContract
public import VHCore
public import VHLockbox
public import VHTransport

/// Where lockbox keys come from: ``LockboxKeys`` (the Secure Enclave with user presence where there is one), or a
/// test's own.
public protocol LockboxKeySource: Sendable {
    func create() throws(LockboxKeyError) -> LockboxKey
    func load(kind: LockboxKeyKind, storedRepresentation: Data, reason: String?) throws(LockboxKeyError) -> LockboxKey
}

extension LockboxKeys: LockboxKeySource {}

/// A lockbox this Mac just created: the node's row and the client's one-time link. `path` is always there
/// (`/lockbox#<token>.<base64url key>`); `link` adds the node's web origin when Desktop knows a usable one.
public struct IssuedLockbox: Sendable {
    public let lockbox: WsModel.Lockbox
    public let path: String
    public let link: URL?
}

/// A collected and decrypted lockbox: the answers (in `SecretBytes`, never stored) against the template this Mac
/// created.
public struct OpenedLockbox: Sendable {
    public let lockbox: WsModel.Lockbox
    public let template: LockboxTemplate
    public let payload: LockboxPayload
}

/// How a lockbox is finished once its answers are dealt with.
public enum LockboxFinish: Sendable, Hashable {
    /// `sealed → collected`: the answers were taken.
    case purge
    /// `open`/`sealed → revoked`: the request is withdrawn (any answer discarded).
    case revoke
    /// Revoked first when still live, then the row removed.
    case delete
}

/// Why a lockbox flow stopped. Each case is one thing the UI says.
public enum LockboxFlowError: Error, Sendable {
    /// The node has no `lockbox.v1`.
    case unavailable
    /// The template the builder made is not one the node would take.
    case template(LockboxTemplate.Invalid)
    /// The key couldn't be made or reloaded.
    case key(LockboxKeyError)
    /// The keychain item couldn't be read or written. At create the lockbox was revoked (`revoked` says whether that
    /// worked), so no link exists that this Mac couldn't open.
    case keyStore(LockboxKeyStore.Failure, revoked: Bool)
    /// The node refused or failed.
    case node(WsError)
    /// The node answered something that doesn't match what was sent (key hash, template hash, opener, token): the
    /// lockbox was revoked.
    case nodeMismatch(String)
    /// This Mac holds no key for the lockbox: another device's or the console's, or already finished here.
    case notThisMac
    /// The node no longer has the lockbox.
    case notFound
    /// The answer is gone or never came: the lockbox is lost, expired, revoked or already collected.
    case gone(LockboxState)
    /// Not sealed yet (still open), or a state this build doesn't know.
    case notSealed(LockboxState?)
    /// The envelope was sealed for a different template than the one this Mac created: the node changed the question.
    case templateMismatch
    /// The person cancelled the Touch ID or password prompt. Nothing changed; opening again asks again.
    case cancelled
    /// The key wouldn't agree for another reason (the enclave key is gone, the Mac is locked).
    case keyUnavailable(String)
    /// The envelope is malformed, for another lockbox, or doesn't decrypt with this Mac's key.
    case envelopeInvalid(String)
    /// It decrypted, but the answers don't fit the template.
    case answersInvalid(LockboxPayload.Invalid)
}

/// The device opener's three flows on one node, each one call for the UI (the server's design/core/lockbox.md,
/// "Openers" `device`, "Lifecycle"; security properties 3 and 7):
///
/// - ``create(_:expiresInSeconds:)``: the template, a fresh key (Secure Enclave, user presence to use), `lockbox.create`
///   with opener `device`, the keychain item, the link.
/// - ``open(_:reason:)``: `lockbox.collect`, then LBX1 with the stored key, public key and *stored* template.
/// - ``finish(_:_:)``: purge, revoke or delete, then the key item goes; ``reconcile()`` drops the items of lockboxes the
///   node no longer has or has closed.
///
/// Decrypted answers are returned, never stored. An actor: flows on one node don't interleave their item writes.
public actor LockboxCoordinator {
    public nonisolated let node: NodeID
    public nonisolated let lockboxes: Lockboxes
    public nonisolated let store: LockboxKeyStore
    private let keys: any LockboxKeySource
    private let linkOrigin: @Sendable () async -> URL?

    /// `linkOrigin` defaults to the node's `email.base_url` (``Lockboxes/linkOrigin()``).
    public init(node: NodeID, transport: any NodeTransport, store: LockboxKeyStore,
                keys: any LockboxKeySource = LockboxKeys(), linkOrigin: (@Sendable () async -> URL?)? = nil) {
        self.node = node
        let lockboxes = Lockboxes(transport)
        self.lockboxes = lockboxes
        self.store = store
        self.keys = keys
        self.linkOrigin = linkOrigin ?? { await lockboxes.linkOrigin() }
    }

    /// Whether the node offers Lockbox (`lockbox.v1`).
    public func isAvailable() async -> Bool { await lockboxes.isAvailable() }

    /// Whether this Mac holds the key for `lockboxID` (so it can open it).
    public nonisolated func holdsKey(for lockboxID: String) -> Bool { keyKind(for: lockboxID) != nil }

    /// Where this Mac keeps the key for `lockboxID` (Secure Enclave or software), or nil when it holds none.
    public nonisolated func keyKind(for lockboxID: String) -> LockboxKeyKind? {
        (try? store.read(node: node, lockbox: lockboxID))?.kind
    }

    // MARK: - Create

    /// Builds the template, makes the key, creates the lockbox with this Mac as its opener and keeps the key. When
    /// the node refuses, nothing is kept; when the key can't be kept after the node created the lockbox, or the
    /// node's answer doesn't match the request, the lockbox is revoked.
    public func create(_ builder: LockboxTemplateBuilder, expiresInSeconds: Int64? = nil)
        async throws(LockboxFlowError) -> IssuedLockbox
    {
        guard await lockboxes.isAvailable() else { throw .unavailable }
        let built: BuiltLockboxTemplate
        do {
            built = try builder.build()
        } catch {
            throw .template(error)
        }
        let key: LockboxKey
        do {
            key = try keys.create()
        } catch {
            throw .key(error)
        }
        let created: Ws.Lockbox.Create.Response
        do {
            created = try await lockboxes.create(template: built.text, keySHA256Hex: key.keySHA256Hex,
                                                 expiresInSeconds: expiresInSeconds)
        } catch {
            throw .node(error)
        }
        let lockbox = created.lockbox

        let path: String
        do {
            path = try Self.checkCreated(created, template: built, key: key)
        } catch {
            _ = await revokeQuietly(lockbox.id)
            throw error
        }
        do {
            try store.save(LockboxKeyItem(nodeID: node, lockboxID: lockbox.id, kind: key.kind,
                                          storedRepresentation: key.storedRepresentation, publicKey: key.publicKey,
                                          template: built.text))
        } catch {
            let revoked = await revokeQuietly(lockbox.id)
            throw .keyStore(error, revoked: revoked)
        }
        let link: URL? = if let origin = await linkOrigin() {
            try? LockboxLink.url(origin: origin, token: created.publicToken, publicKey: key.publicKey)
        } else {
            nil
        }
        return IssuedLockbox(lockbox: lockbox, path: path, link: link)
    }

    /// The node's answer against the request: a UUID id, this Mac as a device opener with this key, this exact
    /// template, a well-formed token. Returns the link's path.
    private static func checkCreated(_ created: Ws.Lockbox.Create.Response, template: BuiltLockboxTemplate,
                                     key: LockboxKey) throws(LockboxFlowError) -> String {
        let lockbox = created.lockbox
        guard UUID(uuidString: lockbox.id) != nil else { throw .nodeMismatch("the lockbox id isn't a UUID") }
        guard lockbox.openerKind == WsModel.Lockbox.OpenerKind.device else {
            throw .nodeMismatch("the opener isn't this device")
        }
        guard lockbox.openerKeySha256.lowercased() == key.keySHA256Hex else {
            throw .nodeMismatch("the node recorded another key")
        }
        guard lockbox.templateSha256.lowercased() == hex(template.sha256) else {
            throw .nodeMismatch("the node recorded another template")
        }
        do {
            return LockboxLink.path + "#" + (try LockboxLink.fragment(token: created.publicToken,
                                                                      publicKey: key.publicKey))
        } catch {
            throw .nodeMismatch("the token isn't one a lockbox link takes")
        }
    }

    private func revokeQuietly(_ id: String) async -> Bool {
        (try? await lockboxes.revoke(id: id)) != nil
    }

    // MARK: - Open

    /// Collects the envelope and opens it with this Mac's key, checked against the template this Mac created (not the
    /// one the node serves). A Secure Enclave key asks for Touch ID or the password; `reason` is what the prompt says.
    /// The node keeps the envelope until ``finish(_:_:)``.
    public func open(_ lockboxID: String, reason: String? = nil) async throws(LockboxFlowError) -> OpenedLockbox {
        guard await lockboxes.isAvailable() else { throw .unavailable }
        let found: LockboxKeyItem?
        do {
            found = try store.read(node: node, lockbox: lockboxID)
        } catch .badLockboxID {
            throw .notThisMac
        } catch {
            throw .keyStore(error, revoked: false)
        }
        guard let item = found else { throw .notThisMac }
        let template: LockboxTemplate
        do {
            template = try LockboxTemplate.parse(item.template)
        } catch {
            throw .keyStore(.corrupt(LockboxKeyStore.itemName(node: node, lockbox: lockboxID)), revoked: false)
        }

        let collected: CollectedLockbox
        do {
            collected = try await lockboxes.collect(id: lockboxID)
        } catch {
            throw await collectFailure(error, lockboxID: lockboxID)
        }
        // The row's template hash first (cheap); the envelope's authenticated hash below is the binding check.
        guard collected.lockbox.templateSha256.lowercased() == Self.hex(LBX1.templateSHA256(item.template)) else {
            throw .templateMismatch
        }
        guard let uuid = UUID(uuidString: lockboxID) else { throw .notThisMac }

        let key: LockboxKey
        do {
            key = try keys.load(kind: item.kind, storedRepresentation: item.storedRepresentation, reason: reason)
        } catch {
            throw .key(error)
        }
        guard key.publicKey == item.publicKey else {
            throw .keyStore(.corrupt(LockboxKeyStore.itemName(node: node, lockbox: lockboxID)), revoked: false)
        }
        let opener = PresenceAwareOpener(key.opener)
        var envelope = collected.envelope.withUnsafeBytes { Data($0) }
        defer { envelope.resetBytes(in: 0..<envelope.count) }
        let plaintext: SecretBytes
        do {
            plaintext = try LBX1.open(envelope: envelope, key: opener, recipientPublicKey: item.publicKey,
                                      lockboxID: uuid, template: item.template)
        } catch {
            switch error {
            case .templateMismatch: throw .templateMismatch
            case .keyUnavailable(let why): throw opener.cancelled ? .cancelled : .keyUnavailable(why)
            case .structure, .lockboxMismatch, .badRecipientKey, .decryptFailed, .badPadding:
                throw .envelopeInvalid(error.reason)
            }
        }
        do {
            return OpenedLockbox(lockbox: collected.lockbox, template: template,
                                 payload: try LockboxPayload.parse(plaintext, template: template))
        } catch {
            throw .answersInvalid(error)
        }
    }

    /// A collect refusal in the flow's words; a `lockbox_not_sealed` asks the node for the state.
    private func collectFailure(_ error: WsError, lockboxID: String) async -> LockboxFlowError {
        switch error {
        case .notFound: return .notFound
        case .refused(let code, _) where code == "lockbox_lost": return .gone(.lost)
        case .refused(let code, _) where code == "lockbox_not_sealed":
            guard let lockbox = try? await lockboxes.get(id: lockboxID) else { return .notSealed(nil) }
            let state = lockbox.lockboxState
            return state.isTerminal ? .gone(state) : .notSealed(state)
        default: return .node(error)
        }
    }

    // MARK: - Finish

    /// Finishes the lockbox on the node, then removes this Mac's key. When the node no longer has it the key goes
    /// too; any other refusal keeps the key (try again, or ``reconcile()`` once the node has closed it). Returns the
    /// row after purge or revoke, nil after delete.
    @discardableResult
    public func finish(_ lockboxID: String, _ how: LockboxFinish = .purge)
        async throws(LockboxFlowError) -> WsModel.Lockbox?
    {
        guard await lockboxes.isAvailable() else { throw .unavailable }
        var row: WsModel.Lockbox?
        do throws(WsError) {
            switch how {
            case .purge:
                row = try await lockboxes.purge(id: lockboxID)
            case .revoke:
                row = try await lockboxes.revoke(id: lockboxID)
            case .delete:
                do throws(WsError) {
                    _ = try await lockboxes.revoke(id: lockboxID)
                } catch {
                    // Already closed: delete it as it is.
                    guard case .refused(let code, _) = error, code == "lockbox_closed" else { throw error }
                }
                try await lockboxes.delete(id: lockboxID)
            }
        } catch {
            guard case .notFound = error else { throw .node(error) }
            row = nil
        }
        do {
            try store.remove(node: node, lockbox: lockboxID)
        } catch .badLockboxID {
            // No item can carry that name.
        } catch {
            throw .keyStore(error, revoked: false)
        }
        return row
    }

    /// Removes the keys of lockboxes this node no longer has, or has closed (collected, revoked, expired, lost).
    /// Nothing is removed when the list can't be read. Returns the lockbox ids whose keys were removed.
    @discardableResult
    public func reconcile() async throws(LockboxFlowError) -> [String] {
        guard await lockboxes.isAvailable() else { throw .unavailable }
        let held: [String]
        do {
            held = try store.lockboxIDs(node: node)
        } catch {
            throw .keyStore(error, revoked: false)
        }
        guard !held.isEmpty else { return [] }
        let rows: [WsModel.Lockbox]
        do {
            rows = try await lockboxes.list()
        } catch {
            throw .node(error)
        }
        let states = Dictionary(rows.map { ($0.id, $0.lockboxState) }, uniquingKeysWith: { a, _ in a })
        var removed: [String] = []
        for id in held where states[id]?.isTerminal ?? true {
            do {
                try store.remove(node: node, lockbox: id)
                removed.append(id)
            } catch .badLockboxID {
                continue
            } catch {
                throw .keyStore(error, revoked: false)
            }
        }
        return removed
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

/// Wraps the opener so a failed agreement says whether the person cancelled the Touch ID or password prompt, which
/// `LBX1.open` folds into `keyUnavailable`.
final class PresenceAwareOpener: LockboxOpenerKey, @unchecked Sendable {
    private let wrapped: any LockboxOpenerKey
    private let lock = NSLock()
    private var sawCancel = false

    init(_ wrapped: any LockboxOpenerKey) { self.wrapped = wrapped }

    var cancelled: Bool { lock.withLock { sawCancel } }

    func agree(_ ephemeral: Data, into z: UnsafeMutableRawBufferPointer) throws {
        do {
            try wrapped.agree(ephemeral, into: z)
        } catch {
            if Self.isUserCancel(error) { lock.withLock { sawCancel = true } }
            throw error
        }
    }

    /// LocalAuthentication's user, app or system cancel, Security's `errSecUserCanceled` or CryptoTokenKit's
    /// `canceledByUser` (how a Secure Enclave operation reports a dismissed prompt), here or as an underlying error.
    static func isUserCancel(_ error: any Error) -> Bool {
        let ns = error as NSError
        switch ns.domain {
        case LAErrorDomain:
            if [LAError.Code.userCancel, .appCancel, .systemCancel].map(\.rawValue).contains(ns.code) { return true }
        case NSOSStatusErrorDomain:
            if ns.code == Int(errSecUserCanceled) { return true }
        case TKErrorDomain:
            if ns.code == TKError.Code.canceledByUser.rawValue { return true }
        default:
            break
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? any Error { return isUserCancel(underlying) }
        return false
    }
}
