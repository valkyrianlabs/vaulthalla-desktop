import CryptoKit
import Foundation
import LocalAuthentication
import Testing
import VHContract
import VHCore
@testable import VHNodes
@testable import VHTransport

/// Identity checks (the server's design/core/identity-gates.md): the approval key answering family `identity` (no
/// target), the one-prompt gate concurrent refusals share, cancel and pause, and the reads older nodes never get.
struct IdentityCheckTests {
    static let context = ApprovalContext(nodeID: "node-1", serverSPKISHA256: Data(repeating: 1, count: 32),
                                         deviceSPKISHA256: Data(repeating: 2, count: 32))
    static let challenge = Data(repeating: 7, count: 32)
    static let expiresAt: Int64 = 1_798_761_600

    /// A node scripted to issue identity challenges (`family`/`target` as given) and verify the signature.
    static func node(signer: SoftwareApprovalKey, family: String = "identity", target: String = "",
                     challengeGate: Beacon? = nil) -> ScriptedNode {
        let node = ScriptedNode()
        node.capabilities.withLock { $0[WsCapability.identityCheck.rawValue] = .yes }
        let payload = DeviceApproval.payload(context, challenge: challenge, family: "identity", target: "",
                                             expiresAt: expiresAt)!
        let challengeAnswer: ScriptedNode.Responder = { _ in
            .ok(["challenge_id": "c1", "challenge": .string(Hex.encode(challenge).lowercased()),
                 "payload_b64": .string(payload.base64EncodedString()), "family": .string(family),
                 "target": .string(target), "expires_at": .integer(expiresAt)])
        }
        if let challengeGate {
            node.answer("device.approval.challenge", gate: challengeGate, challengeAnswer)
        } else {
            node.answer("device.approval.challenge", challengeAnswer)
        }
        node.answer("device.approval.submit") { json in
            guard case .string(let b64) = json["signature_b64"], let der = Data(base64Encoded: b64),
                  let sig = try? P256.Signing.ECDSASignature(derRepresentation: der),
                  signer.key.publicKey.isValidSignature(sig, for: payload)
            else { return .refuse("bad signature", code: "invalid") }
            return .ok(["family": "identity", "target": "", "expires_at": .integer(expiresAt + 600)])
        }
        node.answer("auth.stepup.cancel") { _ in .ok(["cancelled": true]) }
        return node
    }

    @Test func buildsTheIdentityPayloadWithAnEmptyTarget() {
        #expect(DeviceApproval.payload(Self.context, challenge: Self.challenge, family: "identity", target: "",
                                       expiresAt: Self.expiresAt) != nil)
        // Only identity takes no target, and identity never takes one.
        #expect(DeviceApproval.payload(Self.context, challenge: Self.challenge, family: "keys", target: "",
                                       expiresAt: Self.expiresAt) == nil)
        #expect(DeviceApproval.payload(Self.context, challenge: Self.challenge, family: "identity", target: "x",
                                       expiresAt: Self.expiresAt) == nil)
    }

    @Test func answersAnIdentityCheck() async throws {
        let signer = SoftwareApprovalKey()
        let node = Self.node(signer: signer)
        let ends = try await IdentityCheck.verify(signer: signer, context: Self.context, via: node)
        #expect(ends == Self.expiresAt + 600)
        #expect(node.payloads(of: "device.approval.challenge") == [["family": "identity"]])
        #expect(node.count(of: "device.approval.submit") == 1)
    }

    @Test func neverSignsAChallengeForAnotherFamily() async {
        let signer = SoftwareApprovalKey()
        for (family, target) in [("keys", ""), ("identity", "vault:1")] {
            let node = Self.node(signer: signer, family: family, target: target)
            await #expect(throws: DeviceApprovalError.payloadMismatch) {
                try await IdentityCheck.verify(signer: signer, context: Self.context, via: node)
            }
            #expect(node.count(of: "device.approval.submit") == 0)
        }
    }

    /// Worth: catches concurrent refusals each starting their own check (six prompts, six challenges) instead of
    /// joining the one in flight.
    @Test func concurrentRefusalsShareOnePrompt() async {
        let signer = CountingSigner()
        let release = Beacon()
        let node = Self.node(signer: signer.key, challengeGate: release)
        let gate = IdentityCheckGate(.init(transport: node, node: "home",
                                           key: { .ready(signer: signer, context: Self.context) }))
        let stepUp = WsStepUp(family: "identity", target: nil, methods: ["device_approval"], vaultID: 4)
        let outcomes = await withTaskGroup(of: IdentityCheckOutcome.self) { group in
            for _ in 0 ..< 6 { group.addTask { await gate.respond(to: stepUp) } }
            // The first check holds at the node's challenge (no wall-clock delay): the others arrive while it is in
            // flight. A refusal that arrives after the answer shares it through the reuse window, so the count
            // assertions below hold either way; a join that is broken shows as a second challenge.
            #expect(await node.received("device.approval.challenge", count: 1).wait())
            for _ in 0 ..< 100 { await Task.yield() }
            release.fire()
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(outcomes.count == 6 && outcomes.allSatisfy(\.isVerified))
        #expect(signer.count == 1)
        #expect(node.count(of: "device.approval.challenge") == 1)
        // A refusal sent before the answer landed and arriving just after shares it too.
        #expect(await gate.respond(to: stepUp).isVerified)
        #expect(signer.count == 1)
    }

    @Test func aDismissedPromptIsReportedAndSignsNothingOut() async {
        let signer = CountingSigner(error: NSError(domain: LAErrorDomain, code: LAError.Code.userCancel.rawValue))
        let node = Self.node(signer: signer.key)
        let gate = IdentityCheckGate(.init(transport: node, node: "home",
                                           key: { .ready(signer: signer, context: Self.context) }))
        let outcome = await gate.verify(vaultID: 9)
        #expect(outcome == .cancelled)
        #expect(node.payloads(of: "auth.stepup.cancel") == [["family": "identity", "vault_id": 9]])
        #expect(node.count(of: "device.approval.submit") == 0)
    }

    @Test func aPausedCheckSaysHowLong() async {
        let signer = SoftwareApprovalKey()
        let node = Self.node(signer: signer)
        node.answer("device.approval.challenge") { _ in .refuse("Too many failed identity checks", code: "identity_check_paused") }
        node.answer("auth.identity.status") { _ in
            .ok(["verified": false, "expires_in": .null, "idle_seconds": 600, "all_vaults": false,
                 "paused_for": 840, "can_verify": true, "methods": ["device_approval"]])
        }
        let gate = IdentityCheckGate(.init(transport: node, node: "home",
                                           key: { .ready(signer: signer, context: Self.context) }))
        #expect(await gate.verify() == .paused(retryAfterSeconds: 840))
        #expect(IdentityCheckCopy.paused(840).contains("14 minutes"))
    }

    @Test func registersAMissingApprovalKeyInline() async {
        let signer = SoftwareApprovalKey()
        let node = Self.node(signer: signer)
        let registered = Shared(false)
        let gate = IdentityCheckGate(.init(
            transport: node, node: "home",
            key: { registered.value ? .ready(signer: signer, context: Self.context) : .none },
            register: {
                registered.value = true
                return .registered
            }))
        #expect(await gate.verify().isVerified)
        #expect(registered.value)

        // A node that wants its web console for the key: the check says where to set it up.
        let refusing = IdentityCheckGate(.init(transport: node, node: "home", key: { .none },
                                               register: { .consoleApprovalNeeded }))
        guard case .failed(let why) = await refusing.verify() else { Issue.record("expected a failure"); return }
        #expect(why.contains(ApprovalKeySetup.action))
    }

    @Test func noPromptWhileTheAppMayNotAsk() async {
        let signer = CountingSigner()
        let node = Self.node(signer: signer.key)
        let gate = IdentityCheckGate(.init(transport: node, node: "home",
                                           key: { .ready(signer: signer, context: Self.context) },
                                           mayPrompt: { IdentityCheckCopy.appLocked }))
        #expect(await gate.verify() == .failed(IdentityCheckCopy.appLocked))
        #expect(signer.count == 0)
        // The app lock's own unlock signs without asking again (prompting false).
        #expect(await IdentityCheckGate(.init(transport: node, node: "home",
                                              key: { .ready(signer: signer, context: Self.context) },
                                              mayPrompt: { IdentityCheckCopy.appLocked }))
            .verify(prompting: false).isVerified)
    }

    @Test func olderNodesAreAskedNothing() async {
        let node = ScriptedNode()
        #expect(await IdentityCheck.status(via: node) == nil)
        #expect(await IdentityCheck.needsCheck(via: node) == false)
        await IdentityCheck.lock(via: node)
        await IdentityCheck.reportCancel(vaultID: 1, via: node)
        #expect(node.count(of: "auth.identity.status") + node.count(of: "auth.identity.lock")
            + node.count(of: "auth.stepup.cancel") == 0)
    }

    @Test func findsTheNodesThatNeedACheck() async {
        let node = ScriptedNode()
        node.capabilities.withLock { $0[WsCapability.identityCheck.rawValue] = .yes }
        let verified = Shared(false)
        node.answer("auth.identity.status") { _ in
            .ok(["verified": .bool(verified.value), "expires_in": verified.value ? 300 : .null, "idle_seconds": 600,
                 "all_vaults": false, "paused_for": .null, "can_verify": true, "methods": ["device_approval"]])
        }
        node.answer("storage.vault.accessible.list") { _ in
            .ok(["vaults": [Self.accessible(id: 1, protected: false), Self.accessible(id: 2, protected: true)]])
        }
        #expect(await IdentityCheck.needsCheck(via: node))
        #expect(await IdentityCheck.laneRefusalIsIdentityCheck(vaultID: 2, via: node))
        #expect(await IdentityCheck.laneRefusalIsIdentityCheck(vaultID: 1, via: node) == false)
        verified.value = true
        #expect(await IdentityCheck.needsCheck(via: node) == false)
        #expect(await IdentityCheck.laneRefusalIsIdentityCheck(vaultID: 2, via: node) == false)
    }

    static func accessible(id: Int64, protected: Bool) -> JSONValue {
        let name = JSONValue.string("v\(id)")
        return ["id": .integer(id), "name": name, "slug": name, "effective_fuse_name": name, "type": "local",
         "description": "", "quota": 0, "owner_id": 1, "owner": "admin", "is_active": true,
         "created_at": "2026-10-20T12:00:00Z", "browse": .bool(!protected), "manage": true, "via": ["owner"],
         "identity_check": ["required": .bool(protected), "by": protected ? "vault" : .null, "allow_s3": false,
                            "allow_shares": false, "verified": false, "expires_in": .null]]
    }
}

/// A software approval key that counts its signatures, or fails each with `error`.
final class CountingSigner: ApprovalSigner, @unchecked Sendable {
    let key = SoftwareApprovalKey()
    private let error: (any Error)?
    private let signatures = Shared(0)

    init(error: (any Error)? = nil) { self.error = error }

    var count: Int { signatures.value }
    var publicKeySPKI: Data { key.publicKeySPKI }

    func sign(_ payload: Data) throws -> Data {
        if let error { throw error }
        signatures.value += 1
        return try key.sign(payload)
    }
}
