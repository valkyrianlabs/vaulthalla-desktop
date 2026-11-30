import CryptoKit
import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHNodes
@testable import VHTransport

/// Replacing this Mac's approval key with a signature by the current one (device-approvals.md, "Replacing the approval
/// key"), against a node that answers `device.approval.key.replace` as the server does (``FakeReplaceNode``): the
/// payload is checked before the current key signs, the new key takes the old one's place only on `replaced: true`,
/// and every failure before that leaves the old key in use and deletes the new one.
@MainActor
struct ApprovalKeyReplacementTests {
    static let macDeviceID = String(repeating: "ab", count: 32)

    /// A signer that counts its signatures and can refuse (a cancelled Touch ID prompt).
    final class CountingSigner: ApprovalSigner {
        struct Cancelled: Error {}
        let key = SoftwareApprovalKey()
        let state = Mutex((signed: 0, cancels: false))
        var publicKeySPKI: Data { key.publicKeySPKI }
        var signatures: Int { state.withLock { $0.signed } }
        func cancelPrompts() { state.withLock { $0.cancels = true } }
        func sign(_ payload: Data) throws -> Data {
            if state.withLock({ $0.cancels }) { throw Cancelled() }
            state.withLock { $0.signed += 1 }
            return try key.sign(payload)
        }
    }

    /// The keychain items as the app keeps them: the key in use and, while a replacement runs, the staged one.
    final class Slot: ApprovalKeySlot, @unchecked Sendable {
        var inUse: Data
        var inUsePrompt: ApprovalKeyPrompt
        var staged: (Data, ApprovalKeyPrompt)?
        var failPromote = false
        init(_ data: Data, prompt: ApprovalKeyPrompt = .touchIDOrPassword) {
            inUse = data
            inUsePrompt = prompt
        }
        func stage(_ stored: Data, prompt: ApprovalKeyPrompt) throws { staged = (stored, prompt) }
        func promote() throws {
            struct Failed: Error {}
            if failPromote { throw Failed() }
            guard let staged else { throw Failed() }
            inUse = staged.0
            inUsePrompt = staged.1
            self.staged = nil
        }
        func discardStaged() throws { staged = nil }
    }

    static let oldStored = Data("old key".utf8)
    static let newStored = Data("new key".utf8)

    func newKey(_ signer: any ApprovalSigner = SoftwareApprovalKey()) -> NewApprovalKey {
        NewApprovalKey(signer: signer, stored: Self.newStored, prompt: .touchIDWatchOrPassword)
    }

    // MARK: Success

    @Test func theCurrentKeySignsAndTheNewOneTakesItsPlaceOnlyThen() async throws {
        let current = CountingSigner()
        let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
        let slot = Slot(Self.oldStored)
        let new = SoftwareApprovalKey()
        let outcome = try await ApprovalKeyReplacement.replace(current: current, with: newKey(new),
                                                               context: node.context, via: node.session, slot: slot)
        #expect(outcome == .replaced)
        #expect(current.signatures == 1)
        #expect(slot.inUse == Self.newStored && slot.inUsePrompt == .touchIDWatchOrPassword && slot.staged == nil)
        #expect(node.currentHash == FakeReplaceNode.hash(new))
        // Two calls: the new key alone, then with the challenge and the signature; nothing else.
        let calls = node.session.payloads(of: "device.approval.key.replace")
        #expect(calls.count == 2)
        #expect(calls[0]["challenge_id"] == nil && calls[0]["signature_b64"] == nil)
        #expect(calls[0]["public_key_spki_b64"]?.stringValue == new.publicKeySPKI.base64EncodedString())
        #expect(calls[1]["challenge_id"]?.stringValue == "rc1" && calls[1]["signature_b64"] != nil)
    }

    // MARK: Failures leave the old key in use

    @Test func aRefusalBeforeTheChallengeChangesNothing() async throws {
        let current = CountingSigner()
        let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
        node.set { $0.firstRefusal = ("this approval key is already known here", "conflict") }
        let slot = Slot(Self.oldStored)
        let outcome = try await ApprovalKeyReplacement.replace(current: current, with: newKey(),
                                                               context: node.context, via: node.session, slot: slot)
        #expect(outcome == .refused("this approval key is already known here"))
        #expect(current.signatures == 0 && slot.inUse == Self.oldStored && slot.staged == nil)
        #expect(node.currentHash == FakeReplaceNode.hash(current.key))
    }

    @Test func aRefusedSignatureDeletesTheNewKey() async throws {
        for (words, code) in [("the signature doesn't verify", "invalid"), ("the challenge expired", "not_found")] {
            let current = CountingSigner()
            let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
            node.set { $0.secondRefusal = (words, code) }
            let slot = Slot(Self.oldStored)
            let outcome = try await ApprovalKeyReplacement.replace(current: current, with: newKey(),
                                                                   context: node.context, via: node.session, slot: slot)
            #expect(outcome == .refused(words))
            #expect(current.signatures == 1 && slot.inUse == Self.oldStored && slot.staged == nil)
            #expect(node.currentHash == FakeReplaceNode.hash(current.key))
        }
        // `replaced: false` with a signature: kept, and said.
        let current = CountingSigner()
        let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
        node.set { $0.answersNotReplaced = true }
        let slot = Slot(Self.oldStored)
        let outcome = try await ApprovalKeyReplacement.replace(current: current, with: newKey(),
                                                               context: node.context, via: node.session, slot: slot)
        guard case .refused = outcome else { throw TestFailure("expected refused, got \(outcome)") }
        #expect(slot.inUse == Self.oldStored && slot.staged == nil)
    }

    @Test func aCancelledPromptSendsNothingAndDeletesTheNewKey() async throws {
        let current = CountingSigner()
        current.cancelPrompts()
        let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
        let slot = Slot(Self.oldStored)
        await #expect(throws: CountingSigner.Cancelled.self) {
            _ = try await ApprovalKeyReplacement.replace(current: current, with: newKey(),
                                                         context: node.context, via: node.session, slot: slot)
        }
        #expect(node.session.count(of: "device.approval.key.replace") == 1)
        #expect(slot.inUse == Self.oldStored && slot.staged == nil)
    }

    @Test func noAnswerKeepsTheNewKeyStagedAndTheNextTryFindsOutWhichKeyTheNodeHolds() async throws {
        // The node took the new key, but its answer never came: the new key stays staged, never in use.
        let current = CountingSigner()
        let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
        node.set { $0.silentAfterReplacing = true }
        let slot = Slot(Self.oldStored)
        let lost = SoftwareApprovalKey()
        let first = try await ApprovalKeyReplacement.replace(current: current, with: newKey(lost),
                                                             context: node.context, via: node.session, slot: slot)
        #expect(first == .unconfirmed)
        #expect(slot.inUse == Self.oldStored && slot.staged?.0 == Self.newStored)
        #expect(node.currentHash == FakeReplaceNode.hash(lost))

        // The next try: the node's challenge names the staged key as this Mac's, so it is promoted, nothing signed.
        node.set { $0.silentAfterReplacing = false }
        let again = try await ApprovalKeyReplacement.replace(current: current, with: newKey(), staged: lost,
                                                             context: node.context, via: node.session, slot: slot)
        #expect(again == .replaced)
        #expect(current.signatures == 1)
        #expect(slot.inUse == Self.newStored && slot.staged == nil)

        // A staged key the node never took is replaced by the new attempt's and the current key signs as usual.
        let other = CountingSigner()
        let fresh = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: other.key)
        let slot2 = Slot(Self.oldStored)
        slot2.staged = (Data("stale".utf8), .touchIDWatchOrPassword)
        let done = try await ApprovalKeyReplacement.replace(current: other, with: newKey(), staged: SoftwareApprovalKey(),
                                                            context: fresh.context, via: fresh.session, slot: slot2)
        #expect(done == .replaced && other.signatures == 1)
        #expect(slot2.inUse == Self.newStored && slot2.staged == nil)
    }

    @Test func storingFailsAfterTheNodeTookIt_TheKeyStaysStagedForTheNextTry() async throws {
        let current = CountingSigner()
        let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
        let slot = Slot(Self.oldStored)
        slot.failPromote = true
        await #expect(throws: (any Error).self) {
            _ = try await ApprovalKeyReplacement.replace(current: current, with: newKey(),
                                                         context: node.context, via: node.session, slot: slot)
        }
        #expect(slot.inUse == Self.oldStored && slot.staged?.0 == Self.newStored)
    }

    // MARK: The payload is checked before signing

    @Test func aChallengeNotForThisReplacementIsRefusedBeforeSigning() async throws {
        let tamperings: [(String, @Sendable (inout FakeReplaceNode.State) -> Void)] = [
            ("another family", { $0.family = "device.trust" }),
            ("another new key", { $0.namedNew = String(repeating: "0", count: 64) }),
            ("another current key", { $0.namedCurrent = String(repeating: "1", count: 64) }),
            ("another device", { $0.payloadDevice = Data(repeating: 9, count: 32) }),
            ("another node", { $0.payloadNodeID = "srv-other" }),
            ("a malformed target", { $0.targetOverride = "device.approval.key.replace:7:ab" }),
            ("payload bytes that differ from the fields", { $0.expiryInPayload = 1 }),
        ]
        for (what, tamper) in tamperings {
            let current = CountingSigner()
            let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: current.key)
            node.set(tamper)
            let slot = Slot(Self.oldStored)
            await #expect(throws: DeviceApprovalError.payloadMismatch, "\(what)") {
                _ = try await ApprovalKeyReplacement.replace(current: current, with: newKey(),
                                                             context: node.context, via: node.session, slot: slot)
            }
            #expect(current.signatures == 0, "\(what)")
            #expect(node.session.count(of: "device.approval.key.replace") == 1, "\(what)")
            #expect(slot.inUse == Self.oldStored && slot.staged == nil, "\(what)")
        }
    }

    // MARK: No key on the node: today's path

    @Test func aNodeWithoutAKeyForThisMacRegistersTheNewOneAsAFirstKey() async throws {
        let current = CountingSigner()
        let node = FakeReplaceNode(macDeviceID: Self.macDeviceID, current: nil)
        let slot = Slot(Self.oldStored)
        let new = newKey()
        let outcome = try await ApprovalKeyReplacement.replace(current: current, with: new, context: node.context,
                                                               via: node.session, slot: slot)
        #expect(outcome == .noCurrentKey && current.signatures == 0 && slot.inUse == Self.oldStored)

        let approved = Shared(false)
        node.session.answer("device.approval.key.register") { _ in
            approved.value ? .ok(["registered": true])
                : .fail(.stepUpRequired(WsStepUp(family: "device.trust", target: "device.approval.key.register:7:ab",
                                                 methods: ["console_approval"]), message: "approve"))
        }
        let approval: JSONValue = ["approval_id": "a1", "state": "pending", "family": "device.trust",
                                   "target": "device.approval.key.register:7:ab", "summary": "Register",
                                   "device": ["id": 7, "device_id": .string(Self.macDeviceID), "name": "Mac"],
                                   "created_at": 1, "expires_at": 301]
        node.session.answer("device.approval.request") { _ in .ok(approval) }
        node.session.answer("device.approval.status") { _ in
            guard case .object(var object) = approval else { return .ok(approval) }
            object["state"] = approved.value ? "approved" : "pending"
            return .ok(.object(object))
        }
        let waiting = try await ApprovalKeyReplacement.start(new, via: node.session, slot: slot)
        #expect(waiting == .waitingForConsole(approvalID: "a1") && slot.inUse == Self.oldStored)
        approved.value = true
        let done = try await ApprovalKeyReplacement.finish("a1", new: new, via: node.session, slot: slot)
        #expect(done == .replaced && slot.inUse == Self.newStored && slot.staged == nil)

        // A node that keeps one key per device refuses in its words; nothing stored.
        let today = ScriptedNode()
        today.answer("device.approval.key.register") { _ in .refuse("this device already has an approval key", code: "conflict") }
        let slot2 = Slot(Self.oldStored)
        let refused = try await ApprovalKeyReplacement.start(new, via: today, slot: slot2)
        #expect(refused == .refused("this device already has an approval key") && slot2.inUse == Self.oldStored)
    }
}

/// A node answering `device.approval.key.replace` as the server does: the first call (the new key alone) a challenge
/// for exactly this device, its current key and the new key; the second (with the challenge and a signature) verifies
/// the current key's signature over that payload and makes the new key the device's.
final class FakeReplaceNode: Sendable {
    struct State: Sendable {
        var current: P256.Signing.PublicKey?
        var known: Set<String> = []
        var pending: (id: String, new: String, newKey: P256.Signing.PublicKey, payload: Data)?
        var firstRefusal: (String, String)?
        var secondRefusal: (String, String)?
        var answersNotReplaced = false
        var silentAfterReplacing = false
        // Tampering with the challenge.
        var family = "approval_key.replace"
        var namedNew: String?
        var namedCurrent: String?
        var targetOverride: String?
        var payloadDevice: Data?
        var payloadNodeID: String?
        var expiryInPayload: Int64?
    }

    let session = ScriptedNode()
    let state: Mutex<State>
    let serverPin = Data(SHA256.hash(data: Data("server key".utf8)))
    let serverNodeID = "srv-node-1"
    let macDeviceID: String
    static let challenge = Data(repeating: 0x37, count: 32)
    static let expiresAt: Int64 = 1_790_000_120

    var context: ApprovalContext {
        ApprovalContext(nodeID: serverNodeID, serverSPKISHA256: serverPin, deviceSPKISHA256: DeviceApproval.hex(macDeviceID)!)
    }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    var snapshot: State { state.withLock { $0 } }
    var currentHash: String? { snapshot.current.map { Self.hash(spki: $0.derRepresentation) } }

    static func hash(spki: Data) -> String { Hex.encode(Data(SHA256.hash(data: spki))) }
    static func hash(_ signer: any ApprovalSigner) -> String { hash(spki: signer.publicKeySPKI) }
    static func hash(_ key: SoftwareApprovalKey) -> String { hash(spki: key.publicKeySPKI) }

    init(macDeviceID: String, current: SoftwareApprovalKey?) {
        self.macDeviceID = macDeviceID
        var initial = State()
        initial.current = current?.key.publicKey
        if let current { initial.known.insert(Self.hash(current)) }
        state = Mutex(initial)
        session.answer("device.approval.key.replace") { [self] json in
            let s = snapshot
            guard let spkiB64 = json["public_key_spki_b64"]?.stringValue, let spki = Data(base64Encoded: spkiB64),
                  let newKey = try? P256.Signing.PublicKey(derRepresentation: spki)
            else { return .refuse("bad key", code: "invalid") }
            let newHash = Self.hash(spki: spki)
            guard let current = s.current else {
                return .refuse("this device has no approval key", code: "approval_key_unavailable")
            }
            if json["challenge_id"] == nil {
                if let (words, code) = s.firstRefusal { return .refuse(words, code: code) }
                if s.known.contains(newHash) { return .refuse("this approval key is known here", code: "conflict") }
                let currentHash = Self.hash(spki: current.derRepresentation)
                let target = s.targetOverride
                    ?? "device.approval.key.replace:7:\(s.namedCurrent ?? currentHash):\(s.namedNew ?? newHash)"
                var ctx = context
                if let device = s.payloadDevice { ctx.deviceSPKISHA256 = device }
                if let node = s.payloadNodeID { ctx.nodeID = node }
                guard let payload = DeviceApproval.payload(ctx, challenge: Self.challenge, family: s.family, target: target,
                                                           expiresAt: s.expiryInPayload ?? Self.expiresAt)
                else { return .refuse("bad payload", code: "invalid") }
                set { $0.pending = ("rc1", newHash, newKey, payload) }
                return .ok(["replaced": false, "challenge_id": "rc1", "challenge": .string(Hex.encode(Self.challenge)),
                            "payload_b64": .string(payload.base64EncodedString()), "family": .string(s.family),
                            "target": .string(target), "expires_at": .integer(Self.expiresAt)])
            }
            if let (words, code) = s.secondRefusal { return .refuse(words, code: code) }
            guard let pending = s.pending, json["challenge_id"]?.stringValue == pending.id else {
                return .refuse("no such challenge", code: "not_found")
            }
            guard pending.new == newHash else { return .refuse("a challenge for another replacement", code: "invalid") }
            guard let der = json["signature_b64"]?.stringValue.flatMap({ Data(base64Encoded: $0) }),
                  let signature = try? P256.Signing.ECDSASignature(derRepresentation: der),
                  current.isValidSignature(signature, for: pending.payload)
            else { return .refuse("the signature doesn't verify", code: "invalid") }
            if s.answersNotReplaced { return .ok(["replaced": false]) }
            set {
                $0.current = pending.newKey
                $0.known.insert(newHash)
                $0.pending = nil
            }
            if s.silentAfterReplacing { return .fail(.disconnected) }
            return .ok(["replaced": true, "key": .string(newHash)])
        }
    }
}
