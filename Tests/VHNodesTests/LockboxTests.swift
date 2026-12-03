import CryptoKit
import Foundation
import LocalAuthentication
import Synchronization
import Testing
import VHContract
import VHCore
import VHLockbox
@testable import VHTransport
@testable import VHNodes
import VHVaultKeys

/// Lockbox's device opener (the server's design/core/lockbox.md): the `lockbox.*` commands behind `lockbox.v1`, the
/// key items, and the create, open and finish flows against a scripted node that plays the server, with the test
/// sealing as the client's page would.
@Suite struct LockboxTests {
    static let nodeID = NodeID(rawValue: "node-a")
    static let origin = URL(string: "https://vault.example.com")!

    static func builder() -> LockboxTemplateBuilder {
        var b = LockboxTemplateBuilder(title: "Router admin", from: "Cooper", allowNote: true)
        b.addField(label: "Username", kind: .username, required: true)
        b.addField(label: "Password", kind: .password, required: true)
        return b
    }

    static func coordinator(_ node: LockboxNode, items: any AccountItemStore = MemoryAccountItemStore(),
                            keys: any LockboxKeySource = LockboxKeys(preferEnclave: false),
                            origin: URL? = LockboxTests.origin) -> LockboxCoordinator {
        LockboxCoordinator(node: nodeID, transport: node.scripted, store: LockboxKeyStore(items: items), keys: keys,
                           linkOrigin: { origin })
    }

    /// The recipient key in the link's fragment, as the page reads it.
    static func recipientKey(_ path: String) throws -> Data {
        let fragment = try #require(path.split(separator: "#").last)
        var b64 = String(try #require(fragment.split(separator: ".").last))
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        return try #require(Data(base64Encoded: b64))
    }

    static func answers(_ username: String, _ password: String, note: String? = nil) -> SecretBytes {
        var object: [String: Any] = ["v": 1, "fields": ["username": username, "password": password]]
        if let note { object["note"] = note }
        return SecretBytes(try! JSONSerialization.data(withJSONObject: object))
    }

    // MARK: - Create, open, finish

    @Test func createOpenAndPurgeWithThisMacAsTheOpener() async throws {
        let node = LockboxNode()
        let items = MemoryAccountItemStore()
        let flows = Self.coordinator(node, items: items)

        let issued = try await flows.create(Self.builder(), expiresInSeconds: 86_400)
        let id = issued.lockbox.id
        // The request: a device opener with this key's hash, the exact template text, the expiry.
        let sent = try #require(node.scripted.payloads(of: "lockbox.create").first)
        #expect(sent["opener"]?["kind"] == "device")
        #expect(sent["opener"]?["wrap"] == nil)
        #expect(sent["expires_in_seconds"] == 86_400)
        let template = try #require(sent["template"]?.stringValue)
        #expect(template == (try Self.builder().build().text))

        // The key item holds the key, its public key and that template; the index names it.
        let item = try #require(try flows.store.read(node: Self.nodeID, lockbox: id))
        #expect(item.kind == .software && item.template == template && item.publicKey.count == 65)
        // The inspector names a software key as one, never as the Secure Enclave.
        #expect(flows.keyKind(for: id) == .software && flows.keyKind(for: UUID().uuidString) == nil)
        #expect(LockboxKeyKind.software.displayName.hasPrefix("Software key"))
        #expect(sent["opener"]?["key_sha256"]?.stringValue == LockboxLink.keySHA256Hex(item.publicKey))
        #expect(items.names == [LockboxKeyStore.indexName(node: Self.nodeID),
                                LockboxKeyStore.itemName(node: Self.nodeID, lockbox: id)].sorted())
        #expect(!String(describing: item).contains(item.storedRepresentation.base64EncodedString()))

        // The link: the node's origin, /lockbox, the token and this key.
        let token = node.token(for: id)
        #expect(issued.path.hasPrefix("/lockbox#" + token + "."))
        #expect(issued.link?.absoluteString == Self.origin.absoluteString + issued.path)
        #expect(try Self.recipientKey(issued.path) == item.publicKey)

        // The client seals to the link's key; this Mac opens it.
        try node.seal(id, Self.answers("admin", "hunter2-very-secret", note: "rotate soon"),
                      to: try Self.recipientKey(issued.path))
        let opened = try await flows.open(id, reason: "open the answers")
        #expect(opened.payload.answer(for: "username")?.revealValue() == "admin")
        #expect(opened.payload.answer(for: "password")?.revealValue() == "hunter2-very-secret")
        #expect(opened.payload.note.map { String(decoding: $0.withUnsafeBytes { Data($0) }, as: UTF8.self) }
            == "rotate soon")
        #expect(opened.payload.missingRequired.isEmpty)
        #expect(node.scripted.payloads(of: "lockbox.collect") == [["id": .string(id)]])
        // Opening stored nothing: same items, and none holds an answer.
        #expect(items.names.count == 2)
        for name in items.names {
            let data = try #require(try items.read(name))
            #expect(data.range(of: Data("hunter2".utf8)) == nil)
        }

        let row = try await flows.finish(id)
        #expect(row?.lockboxState == .collected)
        #expect(node.scripted.payloads(of: "lockbox.purge") == [["id": .string(id)]])
        #expect(items.names.isEmpty)
        #expect(flows.holdsKey(for: id) == false)
    }

    @Test func withoutAnOriginTheLinkIsItsPathOnly() async throws {
        let node = LockboxNode()
        let flows = Self.coordinator(node, origin: nil)
        let issued = try await flows.create(Self.builder())
        #expect(issued.link == nil)
        #expect(issued.path.hasPrefix("/lockbox#vhl_"))
        #expect(node.scripted.payloads(of: "lockbox.create").first?["expires_in_seconds"] == nil)
    }

    // MARK: - Create failures

    @Test func aRefusedCreateLeavesNoKeyItem() async throws {
        let node = LockboxNode()
        node.scripted.answer("lockbox.create") { _ in .refuse("Lockbox is turned off on this node", code: "lockbox_disabled") }
        let items = MemoryAccountItemStore()
        let flows = Self.coordinator(node, items: items)
        await #expect {
            try await flows.create(Self.builder())
        } throws: { error in
            guard case LockboxFlowError.node(.refused(let code, _)) = error else { return false }
            return code == "lockbox_disabled"
        }
        #expect(items.names.isEmpty)
        #expect(node.scripted.count(of: "lockbox.revoke") == 0)
    }

    @Test func anInvalidTemplateIsRefusedUnsent() async throws {
        let node = LockboxNode()
        let flows = Self.coordinator(node)
        await #expect {
            try await flows.create(LockboxTemplateBuilder(title: "No fields"))
        } throws: { error in
            if case LockboxFlowError.template = error { return true }
            return false
        }
        #expect(node.scripted.count(of: "lockbox.create") == 0)
    }

    @Test func whenTheKeyCantBeKeptTheLockboxIsRevoked() async throws {
        let node = LockboxNode()
        let items = RefusingItemStore()
        let flows = Self.coordinator(node, items: items)
        await #expect {
            try await flows.create(Self.builder())
        } throws: { error in
            guard case LockboxFlowError.keyStore(.store, let revoked) = error else { return false }
            return revoked
        }
        let id = try #require(node.ids.first)
        #expect(node.scripted.payloads(of: "lockbox.revoke") == [["id": .string(id)]])
        #expect(node.state(id) == .revoked)
        #expect(items.backing.names.isEmpty)
    }

    @Test func aNodeThatRecordsAnotherKeyIsRevokedAndNothingKept() async throws {
        let node = LockboxNode()
        node.tamperKeyHash = true
        let items = MemoryAccountItemStore()
        let flows = Self.coordinator(node, items: items)
        await #expect {
            try await flows.create(Self.builder())
        } throws: { error in
            if case LockboxFlowError.nodeMismatch = error { return true }
            return false
        }
        #expect(node.scripted.count(of: "lockbox.revoke") == 1)
        #expect(items.names.isEmpty)
    }

    // MARK: - Open failures

    @Test func anotherDevicesLockboxIsNotThisMacs() async throws {
        let node = LockboxNode()
        let flows = Self.coordinator(node)
        let id = UUID().uuidString.lowercased()
        await #expect {
            try await flows.open(id)
        } throws: { error in
            if case LockboxFlowError.notThisMac = error { return true }
            return false
        }
        await #expect {
            try await flows.open("not-a-uuid")
        } throws: { error in
            if case LockboxFlowError.notThisMac = error { return true }
            return false
        }
        #expect(node.scripted.count(of: "lockbox.collect") == 0)
    }

    @Test func anEnvelopeSealedForAChangedQuestionIsRefused() async throws {
        let node = LockboxNode()
        let flows = Self.coordinator(node)
        let issued = try await flows.create(Self.builder())
        let id = issued.lockbox.id
        // The node served the client another question but kept the original hash on its row.
        var changed = Self.builder()
        changed.title = "Bank login"
        try node.seal(id, Self.answers("admin", "pw"), to: try Self.recipientKey(issued.path),
                      template: try changed.build().text)
        await #expect {
            try await flows.open(id)
        } throws: { error in
            if case LockboxFlowError.templateMismatch = error { return true }
            return false
        }
        // A row whose template hash changed is refused before the key is used.
        node.rewriteRowTemplateHash(id)
        await #expect {
            try await flows.open(id)
        } throws: { error in
            if case LockboxFlowError.templateMismatch = error { return true }
            return false
        }
        #expect(flows.holdsKey(for: id))
    }

    @Test func lostExpiredAndUnansweredLockboxesSayWhich() async throws {
        let node = LockboxNode()
        let flows = Self.coordinator(node)
        let id = try await flows.create(Self.builder()).lockbox.id

        await #expect {
            try await flows.open(id)
        } throws: { error in
            guard case LockboxFlowError.notSealed(let state) = error else { return false }
            return state == .open
        }
        node.setState(id, .expired)
        await #expect {
            try await flows.open(id)
        } throws: { error in
            guard case LockboxFlowError.gone(let state) = error else { return false }
            return state == .expired
        }
        node.setState(id, .sealed)
        node.scripted.answer("lockbox.collect") { _ in
            .refuse("The sealed envelope is no longer held (the lockbox is lost)", code: "lockbox_lost")
        }
        await #expect {
            try await flows.open(id)
        } throws: { error in
            guard case LockboxFlowError.gone(let state) = error else { return false }
            return state == .lost
        }
        node.scripted.answer("lockbox.collect") { _ in .refuse("Lockbox not found", code: "not_found") }
        await #expect {
            try await flows.open(id)
        } throws: { error in
            if case LockboxFlowError.notFound = error { return true }
            return false
        }
    }

    @Test func aCancelledPromptIsCancelledNotAFailure() async throws {
        let node = LockboxNode()
        let cancelling = PromptingKeys(failure: LAError(.userCancel))
        let flows = Self.coordinator(node, keys: cancelling)
        let issued = try await flows.create(Self.builder())
        try node.seal(issued.lockbox.id, Self.answers("a", "b"), to: try Self.recipientKey(issued.path))
        await #expect {
            try await flows.open(issued.lockbox.id)
        } throws: { error in
            if case LockboxFlowError.cancelled = error { return true }
            return false
        }
        #expect(flows.holdsKey(for: issued.lockbox.id))

        // Any other agreement failure is the key being unavailable.
        let broken = Self.coordinator(node, items: MemoryAccountItemStore(),
                                      keys: PromptingKeys(failure: LockboxKeyError.unusable("enclave key gone")))
        let other = try await broken.create(Self.builder())
        try node.seal(other.lockbox.id, Self.answers("a", "b"), to: try Self.recipientKey(other.path))
        await #expect {
            try await broken.open(other.lockbox.id)
        } throws: { error in
            if case LockboxFlowError.keyUnavailable = error { return true }
            return false
        }
    }

    @Test func cancellationIsRecognisedWhereverTheSystemReportsIt() {
        #expect(PresenceAwareOpener.isUserCancel(LAError(.userCancel)))
        #expect(PresenceAwareOpener.isUserCancel(LAError(.systemCancel)))
        #expect(PresenceAwareOpener.isUserCancel(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecUserCanceled))))
        let wrapped = NSError(domain: "CryptoKit", code: 3, userInfo: [NSUnderlyingErrorKey: LAError(.appCancel)])
        #expect(PresenceAwareOpener.isUserCancel(wrapped))
        #expect(!PresenceAwareOpener.isUserCancel(LAError(.authenticationFailed)))
        #expect(!PresenceAwareOpener.isUserCancel(LockboxKeyError.unusable("x")))
    }

    // MARK: - Finish and reconcile

    @Test func finishingKeepsTheKeyUnlessTheNodeLetGo() async throws {
        let node = LockboxNode()
        let items = MemoryAccountItemStore()
        let flows = Self.coordinator(node, items: items)
        let id = try await flows.create(Self.builder()).lockbox.id

        // Purge refused (not sealed): the key stays.
        await #expect {
            try await flows.finish(id, .purge)
        } throws: { error in
            guard case LockboxFlowError.node(.refused(let code, _)) = error else { return false }
            return code == "lockbox_not_sealed"
        }
        #expect(flows.holdsKey(for: id))

        // Revoke: the key goes.
        let row = try await flows.finish(id, .revoke)
        #expect(row?.lockboxState == .revoked)
        #expect(items.names.isEmpty)

        // The node no longer has it: the key goes too.
        let gone = try await flows.create(Self.builder()).lockbox.id
        node.forget(gone)
        #expect(try await flows.finish(gone, .purge) == nil)
        #expect(items.names.isEmpty)
    }

    @Test func deleteRevokesALiveLockboxFirst() async throws {
        let node = LockboxNode()
        let flows = Self.coordinator(node)
        let live = try await flows.create(Self.builder()).lockbox.id
        #expect(try await flows.finish(live, .delete) == nil)
        #expect(node.scripted.payloads(of: "lockbox.revoke") == [["id": .string(live)]])
        #expect(node.scripted.payloads(of: "lockbox.delete") == [["id": .string(live)]])
        #expect(node.ids.isEmpty)

        let closed = try await flows.create(Self.builder()).lockbox.id
        node.setState(closed, .expired)
        try await flows.finish(closed, .delete)
        #expect(node.scripted.count(of: "lockbox.revoke") == 2)
        #expect(node.ids.isEmpty)
        #expect(flows.holdsKey(for: closed) == false)
    }

    @Test func reconcileDropsKeysOfClosedAndMissingLockboxes() async throws {
        let node = LockboxNode()
        let items = MemoryAccountItemStore()
        let flows = Self.coordinator(node, items: items)
        let open = try await flows.create(Self.builder()).lockbox.id
        let sealed = try await flows.create(Self.builder()).lockbox.id
        let collected = try await flows.create(Self.builder()).lockbox.id
        let missing = try await flows.create(Self.builder()).lockbox.id
        node.setState(sealed, .sealed)
        node.setState(collected, .collected)
        node.forget(missing)

        // The list can't be read: nothing goes.
        node.scripted.answer("lockbox.list") { _ in .fail(.disconnected) }
        await #expect(throws: LockboxFlowError.self) { try await flows.reconcile() }
        #expect(try flows.store.lockboxIDs(node: Self.nodeID).count == 4)

        node.answerList()
        let removed = try await flows.reconcile()
        #expect(Set(removed) == [collected, missing])
        #expect(Set(try flows.store.lockboxIDs(node: Self.nodeID)) == [open, sealed])
        #expect(flows.holdsKey(for: open) && flows.holdsKey(for: sealed))
        #expect(items.names.count == 3)
    }

    // MARK: - Capability gating

    @Test func withoutLockboxV1NothingIsSent() async throws {
        for support in [ProtocolSupport.no, .unknown] {
            let node = LockboxNode(capability: support)
            let flows = Self.coordinator(node)
            #expect(await flows.isAvailable() == false)
            for flow in [{ _ = try await flows.create(Self.builder()) },
                         { _ = try await flows.open(UUID().uuidString) },
                         { _ = try await flows.finish(UUID().uuidString) },
                         { _ = try await flows.reconcile() }] as [@Sendable () async throws -> Void] {
                await #expect {
                    try await flow()
                } throws: { error in
                    if case LockboxFlowError.unavailable = error { return true }
                    return false
                }
            }
            let api = Lockboxes(node.scripted)
            await #expect(throws: WsError.self) { try await api.list() }
            await #expect(throws: WsError.self) { try await api.collect(id: UUID().uuidString) }
            for command in ["lockbox.create", "lockbox.list", "lockbox.collect", "lockbox.purge", "lockbox.revoke",
                            "lockbox.delete", "lockbox.get"] {
                #expect(node.scripted.count(of: command) == 0, "\(command)")
            }
        }
        #expect(WsCapability.used.contains(.lockbox))
        #expect(WsContract.capabilities["lockbox.v1"] != nil)
    }

    // MARK: - Events and states

    @Test func theChangedPushIsReadFromItsFrame() {
        func frame(_ command: String, _ data: JSONValue?, requestId: String? = nil) -> UnsolicitedMessage {
            UnsolicitedMessage(command: command, status: nil, requestId: requestId, data: data, message: nil,
                               frame: .null)
        }
        let id = "0f8e7c6a-1b2c-4d3e-8f90-a1b2c3d4e5f6"
        #expect(LockboxChange(frame("lockbox.changed", ["lockbox_id": .string(id), "state": "sealed"]))
            == LockboxChange(lockboxID: id, state: .sealed))
        #expect(LockboxChange(frame("lockbox.changed", ["lockbox_id": .string(id), "state": "frozen"]))?.state
            == .other("frozen"))
        #expect(LockboxChange(frame("lockbox.changed", ["state": "sealed"])) == nil)
        #expect(LockboxChange(frame("lockbox.changed", ["lockbox_id": .string(id), "state": "sealed"],
                                    requestId: "r1")) == nil)
        #expect(LockboxChange(frame("health.changed", ["revision": 3])) == nil)
        #expect(HealthChange(frame("lockbox.changed", ["lockbox_id": .string(id), "state": "sealed"])) == nil)
        let event = NodeSession.Event.lockboxChanged(LockboxChange(lockboxID: id, state: .collected))
        guard case .lockboxChanged(let change) = event else {
            Issue.record("not a lockbox event")
            return
        }
        #expect(change.state.isTerminal)
    }

    @Test func statesKnowWhichAreTerminal() {
        #expect(["collected", "revoked", "expired", "lost"].allSatisfy { LockboxState($0).isTerminal })
        #expect(!LockboxState("open").isTerminal && !LockboxState("sealed").isTerminal)
        #expect(!LockboxState("frozen").isTerminal)
        #expect(LockboxState("frozen").rawValue == "frozen")
    }

    @Test func theKeyStoreRefusesNamesThatArentLockboxIDs() throws {
        let store = LockboxKeyStore(items: MemoryAccountItemStore())
        #expect(throws: LockboxKeyStore.Failure.badLockboxID) {
            try store.save(LockboxKeyItem(nodeID: Self.nodeID, lockboxID: "../x", kind: .software,
                                          storedRepresentation: Data(), publicKey: Data(), template: ""))
        }
        #expect(throws: LockboxKeyStore.Failure.badLockboxID) { _ = try store.read(node: Self.nodeID, lockbox: "x") }
    }
}

// MARK: - Test doubles

/// A scripted node playing the server's lockbox handlers: rows in memory, the envelope held while sealed.
final class LockboxNode: Sendable {
    struct Row: Sendable {
        var model: WsModel.Lockbox
        var token: String
        var envelope: Data?
    }

    let scripted = ScriptedNode()
    private let rows = Mutex<[String: Row]>([:])
    private let order = Mutex<[String]>([])
    private let tamper = Mutex(false)

    var tamperKeyHash: Bool {
        get { tamper.withLock { $0 } }
        set { tamper.withLock { $0 = newValue } }
    }

    var ids: [String] { order.withLock { o in rows.withLock { r in o.filter { r[$0] != nil } } } }

    init(capability: ProtocolSupport = .yes) {
        scripted.capabilities.withLock { $0[WsCapability.lockbox.rawValue] = capability }
        scripted.answer("lockbox.create") { [self] payload in create(payload) }
        scripted.answer("lockbox.get") { [self] payload in
            guard let row = row(payload) else { return .refuse("Lockbox not found", code: "not_found") }
            return .ok(["lockbox": FleetSamples.json(row.model)])
        }
        scripted.answer("lockbox.collect") { [self] payload in
            guard let row = row(payload) else { return .refuse("Lockbox not found", code: "not_found") }
            guard row.model.state == "sealed", let envelope = row.envelope else {
                return .refuse("The lockbox is \(row.model.state), not sealed", code: "lockbox_not_sealed")
            }
            return .ok(["lockbox": FleetSamples.json(row.model), "envelope": .string(envelope.base64EncodedString())])
        }
        scripted.answer("lockbox.purge") { [self] payload in
            transition(payload, from: ["sealed"], to: .collected, refusal: "lockbox_not_sealed")
        }
        scripted.answer("lockbox.revoke") { [self] payload in
            transition(payload, from: ["open", "sealed"], to: .revoked, refusal: "lockbox_closed")
        }
        scripted.answer("lockbox.delete") { [self] payload in
            guard let row = row(payload) else { return .refuse("Lockbox not found", code: "not_found") }
            guard row.model.lockboxState.isTerminal else {
                return .refuse("Only a closed lockbox can be deleted", code: "lockbox_not_terminal")
            }
            forget(row.model.id)
            return .ok(["id": .string(row.model.id), "deleted": true])
        }
        answerList()
    }

    func answerList() {
        scripted.answer("lockbox.list") { [self] _ in
            let models = ids.compactMap { id in rows.withLock { $0[id]?.model } }
            return .ok(["lockboxes": .array(models.map { model in
                var listed = model
                listed.template = nil
                return FleetSamples.json(listed)
            })])
        }
    }

    func token(for id: String) -> String { rows.withLock { $0[id]?.token ?? "" } }
    func state(_ id: String) -> LockboxState? { rows.withLock { $0[id]?.model.lockboxState } }
    func setState(_ id: String, _ state: LockboxState) { rows.withLock { $0[id]?.model.state = state.rawValue } }
    func forget(_ id: String) { _ = rows.withLock { $0.removeValue(forKey: id) } }

    func rewriteRowTemplateHash(_ id: String) {
        rows.withLock { $0[id]?.model.templateSha256 = String(repeating: "ab", count: 32) }
    }

    /// What the client's page does: seal to the link's key against the template it was served, then submit.
    func seal(_ id: String, _ answers: SecretBytes, to recipient: Data, template: String? = nil) throws {
        let served = try #require(rows.withLock { $0[id]?.model.template })
        let envelope = try LBX1.seal(payload: answers, recipientPublicKey: recipient,
                                     lockboxID: try #require(UUID(uuidString: id)), template: template ?? served)
        rows.withLock {
            $0[id]?.envelope = envelope
            $0[id]?.model.state = "sealed"
        }
    }

    private func row(_ payload: JSONValue) -> Row? {
        guard let id = payload["id"]?.stringValue else { return nil }
        return rows.withLock { $0[id] }
    }

    private func create(_ payload: JSONValue) -> ScriptedNode.Reply {
        guard let template = payload["template"]?.stringValue,
              payload["opener"]?["kind"] == "device",
              let keyHash = payload["opener"]?["key_sha256"]?.stringValue
        else { return .refuse("bad create", code: "invalid") }
        let id = UUID().uuidString.lowercased()
        let token = "vhl_\(UUID().uuidString.lowercased())_" + String(repeating: "0123456789abcdefghjkmnpqrstvwxyz", count: 2)
            .prefix(52)
        let templateHash = LBX1.templateSHA256(template).map { String(format: "%02x", $0) }.joined()
        let model = WsModel.Lockbox(
            id: id, ownerID: 1, title: "Router admin", template: template, templateSha256: templateHash,
            state: "open", openerKind: "device", openerDeviceID: 4,
            openerKeySha256: tamperKeyHash ? String(repeating: "0", count: 64) : keyHash,
            createdAt: 1_795_000_000, expiresAt: 1_795_604_800)
        rows.withLock { $0[id] = Row(model: model, token: token) }
        order.withLock { $0.append(id) }
        return .ok(["lockbox": FleetSamples.json(model), "public_token": .string(token),
                    "public_url_path": .string("/lockbox#\(token)")])
    }

    private func transition(_ payload: JSONValue, from: Set<String>, to: LockboxState, refusal: String)
        -> ScriptedNode.Reply
    {
        guard let id = payload["id"]?.stringValue else { return .refuse("Lockbox not found", code: "not_found") }
        return rows.withLock { rows in
            guard var row = rows[id] else { return .refuse("Lockbox not found", code: "not_found") }
            guard from.contains(row.model.state) else {
                return .refuse("The lockbox is \(row.model.state)", code: refusal)
            }
            row.model.state = to.rawValue
            row.envelope = nil
            rows[id] = row
            return .ok(["lockbox": FleetSamples.json(row.model)])
        }
    }
}

/// An item store that refuses every write.
final class RefusingItemStore: AccountItemStore, Sendable {
    let backing = MemoryAccountItemStore()
    func read(_ name: String) throws -> Data? { try backing.read(name) }
    func write(_ name: String, _ data: Data) throws { throw AccountItemError.keychain(-25_308) }
    func delete(_ name: String) throws { try backing.delete(name) }
}

/// Software keys whose reloaded opener fails as a Secure Enclave prompt would.
struct PromptingKeys: LockboxKeySource {
    let failure: any Error & Sendable

    struct Failing: LockboxOpenerKey {
        let failure: any Error & Sendable
        func agree(_ ephemeral: Data, into z: UnsafeMutableRawBufferPointer) throws { throw failure }
    }

    func create() throws(LockboxKeyError) -> LockboxKey { try LockboxKeys(preferEnclave: false).create() }

    func load(kind: LockboxKeyKind, storedRepresentation: Data, reason: String?) throws(LockboxKeyError) -> LockboxKey {
        let real = try LockboxKeys(preferEnclave: false).load(kind: kind, storedRepresentation: storedRepresentation,
                                                               reason: reason)
        return LockboxKey(kind: kind, publicKey: real.publicKey, storedRepresentation: storedRepresentation,
                          opener: Failing(failure: failure))
    }
}
