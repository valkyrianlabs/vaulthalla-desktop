import Foundation
import Testing
import VHContract
import VHCore
@testable import VHNodes
@testable import VHTransport

/// Set Up Approvals on This Mac (``ApprovalKeySetup``): a first approval key, registered once a person approved it in
/// the node's web console, stored here only once the node took it; and the words that send people to it.
@MainActor
struct ApprovalKeySetupTests {
    /// Where the app keeps the key: empty until the setup stores one.
    final class Slot: ApprovalKeySlot, @unchecked Sendable {
        var inUse: (Data, ApprovalKeyPrompt)?
        var staged: (Data, ApprovalKeyPrompt)?
        func stage(_ stored: Data, prompt: ApprovalKeyPrompt) throws { staged = (stored, prompt) }
        func promote() throws {
            struct Nothing: Error {}
            guard let staged else { throw Nothing() }
            inUse = staged
            self.staged = nil
        }
        func discardStaged() throws { staged = nil }
    }

    nonisolated static let stored = Data("new key".utf8)
    nonisolated static let target = "device.approval.key.register:7:ab"

    func newKey(_ signer: SoftwareApprovalKey = SoftwareApprovalKey()) -> NewApprovalKey {
        NewApprovalKey(signer: signer, stored: Self.stored, prompt: .touchIDWatchOrPassword)
    }

    /// A node that wants a console approval for the registration; `state` is what `device.approval.status` says.
    func consoleNode(state: Shared<String>) -> ScriptedNode {
        let node = ScriptedNode()
        node.answer("device.approval.key.register") { _ in
            state.value == "approved" ? .ok(["registered": true])
                : .fail(.stepUpRequired(WsStepUp(family: "device.trust", target: Self.target,
                                                 methods: ["console_approval"]), message: "approve"))
        }
        let approval: JSONValue = ["approval_id": "a1", "state": "pending", "family": "device.trust",
                                   "target": .string(Self.target), "summary": "Register",
                                   "device": ["id": 7, "device_id": .string(String(repeating: "ab", count: 32)),
                                              "name": "Mac"],
                                   "created_at": 1, "expires_at": 301]
        node.answer("device.approval.request") { _ in .ok(approval) }
        node.answer("device.approval.status") { _ in
            guard case .object(var object) = approval else { return .ok(approval) }
            object["state"] = .string(state.value)
            return .ok(.object(object))
        }
        return node
    }

    @Test func aNodeThatTakesTheKeyAtOnceStoresItWithTheWatchPrompt() async throws {
        let node = ScriptedNode()
        node.answer("device.approval.key.register") { _ in .ok(["registered": true]) }
        let slot = Slot()
        let signer = SoftwareApprovalKey()
        var waited = 0
        let outcome = try await ApprovalKeySetup.register(newKey(signer), via: node, slot: slot,
                                                          sleep: { _ in }, waitingForConsole: { _ in waited += 1 })
        #expect(outcome == .registered && waited == 0)
        #expect(slot.inUse?.0 == Self.stored && slot.inUse?.1 == .touchIDWatchOrPassword && slot.staged == nil)
        let sent = node.payloads(of: "device.approval.key.register")
        #expect(sent.count == 1)
        #expect(sent[0]["public_key_spki_b64"]?.stringValue == signer.publicKeySPKI.base64EncodedString())
    }

    @Test func theConsoleApprovalIsPolledAndTheKeyStoredOnlyOnceGiven() async throws {
        let state = Shared("pending")
        let node = consoleNode(state: state)
        let slot = Slot()
        var told: [String] = []
        var polls = 0
        let outcome = try await ApprovalKeySetup.register(newKey(), via: node, slot: slot, sleep: { _ in
            // Nothing is stored while the person hasn't approved.
            #expect(slot.inUse == nil && slot.staged == nil)
            polls += 1
            if polls == 3 { state.value = "approved" }
        }, waitingForConsole: { told.append($0) })
        #expect(outcome == .registered)
        #expect(told == ["a1"], "told once, however long it waits")
        #expect(node.count(of: "device.approval.status") == 3)
        #expect(slot.inUse?.0 == Self.stored)
        // The console shows the words the Mac tells the person to look for.
        let request = node.payloads(of: "device.approval.request")
        #expect(request.count == 1)
        #expect(request[0]["summary"]?.stringValue == ApprovalKeySetup.consoleSummary)
        #expect(request[0]["family"]?.stringValue == "device.trust")
        #expect(request[0]["target"]?.stringValue == Self.target)
        #expect(ApprovalKeySetup.waiting(node: "nas").contains("\u{201C}\(ApprovalKeySetup.consoleSummary)\u{201D}"))
        #expect(ApprovalKeySetup.waiting(node: "nas").contains("nas's web console"))
    }

    @Test func aDeniedOrExpiredApprovalStoresNothing() async throws {
        for answer in ["denied", "expired"] {
            let state = Shared("pending")
            let node = consoleNode(state: state)
            let slot = Slot()
            let outcome = try await ApprovalKeySetup.register(newKey(), via: node, slot: slot,
                                                              sleep: { _ in state.value = answer },
                                                              waitingForConsole: { _ in })
            #expect(outcome == .notApproved(answer))
            #expect(slot.inUse == nil && slot.staged == nil)
        }
    }

    @Test func aRefusalIsInTheNodesWordsAndStoresNothing() async throws {
        let node = ScriptedNode()
        node.answer("device.approval.key.register") { _ in
            .refuse("this device already has an approval key", code: "conflict")
        }
        let slot = Slot()
        let outcome = try await ApprovalKeySetup.register(newKey(), via: node, slot: slot, sleep: { _ in },
                                                          waitingForConsole: { _ in })
        #expect(outcome == .refused("this device already has an approval key"))
        #expect(slot.inUse == nil && slot.staged == nil)

        // A refusal while polling, too.
        let state = Shared("pending")
        let polled = consoleNode(state: state)
        polled.answer("device.approval.status") { _ in .refuse("no such approval", code: "not_found") }
        let outcome2 = try await ApprovalKeySetup.register(newKey(), via: polled, slot: slot, sleep: { _ in },
                                                           waitingForConsole: { _ in })
        #expect(outcome2 == .refused("no such approval") && slot.inUse == nil)
    }

    @Test func inlineANodeThatWantsItsConsoleAsksNothingThereAndStoresNothing() async throws {
        // A backup run sets a key up in passing: it never waits for, or requests, a console approval.
        let node = consoleNode(state: Shared("pending"))
        let slot = Slot()
        var told = 0
        let outcome = try await ApprovalKeySetup.register(newKey(), via: node, slot: slot, waitForConsole: false,
                                                          sleep: { _ in Issue.record("polled") },
                                                          waitingForConsole: { _ in told += 1 })
        #expect(outcome == .consoleApprovalNeeded && told == 0)
        #expect(node.count(of: "device.approval.key.register") == 1)
        #expect(node.count(of: "device.approval.request") == 0)
        #expect(slot.inUse == nil && slot.staged == nil)

        // A node that lets a paired Mac register its first key on its own takes it at once.
        let open = ScriptedNode()
        open.answer("device.approval.key.register") { _ in .ok(["registered": true]) }
        let taken = try await ApprovalKeySetup.register(newKey(), via: open, slot: slot, waitForConsole: false,
                                                        sleep: { _ in }, waitingForConsole: { _ in })
        #expect(taken == .registered && slot.inUse?.0 == Self.stored)
    }

    @Test func cancellingWhileWaitingStoresNothing() async throws {
        let node = consoleNode(state: Shared("pending"))
        let slot = Slot()
        await #expect(throws: CancellationError.self) {
            _ = try await ApprovalKeySetup.register(newKey(), via: node, slot: slot,
                                                    sleep: { _ in throw CancellationError() },
                                                    waitingForConsole: { _ in })
        }
        #expect(slot.inUse == nil && slot.staged == nil)
    }

    // MARK: Words

    @Test func theWordsSendPeopleToTheActionNotToVaulthallaCloud() {
        let explanation = ApprovalKeySetup.explanation(node: "nas")
        for part in ["Secure Enclave", "nas's web console", "once", "Touch ID", "Apple Watch", "password"] {
            #expect(explanation.contains(part), "\(part)")
        }
        let pointers = [
            ApprovalKeySetup.hint(node: "nas"),
            AgentPairing.Failure.noApprovalKey.description,
            DevicePairingApproval.Failure.needsApprovalKey("nas").description,
        ]
        for text in pointers {
            #expect(text.contains(ApprovalKeySetup.action), "\(text)")
            #expect(text.contains("Devices › This Mac"), "\(text)")
            #expect(!text.contains("Vaulthalla Cloud"), "\(text)")
        }
        #expect(ApprovalKeySetup.action == "Set Up Approvals on This Mac…")
    }
}
