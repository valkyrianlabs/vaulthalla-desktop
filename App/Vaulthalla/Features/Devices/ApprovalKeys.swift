import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import VHCloud
import VHContract
import VHCore
import VHNodes

/// This Mac's approval keys, one per node (server #361): Secure Enclave P-256 signing keys whose data representations
/// live in the account's app-only keychain items (`approval-key.<node id>`), written only by the credential owner.
/// Beside each, `approval-key-prompt.<node id>` records what its signatures ask for (``ApprovalKeyPrompt``): a key
/// without that record was made before Apple Watch approval and asks for Touch ID or the password. While a replacement
/// runs, the new key waits in `approval-key-next.<node id>` (and `approval-key-next-prompt.<node id>`), never used to
/// sign, until the node took it (``replace(for:via:waitingForConsole:)``).
///
/// The app holds exactly one (``AppModel/approvals``), whatever Vaulthalla Cloud is doing: pairing approvals, AI apps'
/// scopes and the Cloud section all sign with it. Views that show a key's state observe it, so a key set up or replaced
/// anywhere shows everywhere.
@MainActor
@Observable
final class ApprovalKeys {
    @ObservationIgnored private let items: LeasedAccountItems
    /// Nodes whose key this Mac registered or replaced since launch.
    private var registered: Set<NodeID> = []
    /// Bumped whenever a key is stored here: what views observe, since the keychain itself isn't observable.
    private var revision = 0

    init(items: LeasedAccountItems) { self.items = items }

    private func name(_ id: NodeID) -> String { "approval-key.\(id.rawValue)" }
    private func promptName(_ id: NodeID) -> String { "approval-key-prompt.\(id.rawValue)" }
    private func stagedName(_ id: NodeID) -> String { "approval-key-next.\(id.rawValue)" }
    private func stagedPromptName(_ id: NodeID) -> String { "approval-key-next-prompt.\(id.rawValue)" }

    /// What a new key asks for: Touch ID, Apple Watch or the password in a signed build.
    private var newPrompt: ApprovalKeyPrompt {
        AccountKeychain.accessGroup() != nil ? .touchIDWatchOrPassword : .none
    }

    /// The node's approval key. A new one is made only by ``setUp(on:via:waitForConsole:waitingForConsole:)`` or
    /// ``replace(for:via:waitingForConsole:)``, and kept only once the node took it.
    func signer(for id: NodeID) throws -> any ApprovalSigner {
        guard let stored = try items.items.read(name(id)) else { throw DeviceApprovalError.keyUnavailable }
        return try EnclaveApprovalKey(storedRepresentation: stored)
    }

    /// The node's approval key signing with `context`, an `LAContext` that already passed (the app lock's unlock), so
    /// its signature asks nothing more: unlocking Vaulthalla answers the nodes' identity checks with one prompt.
    func signer(for id: NodeID, authenticatedBy context: LAContext) throws -> any ApprovalSigner {
        guard let stored = try items.items.read(name(id)) else { throw DeviceApprovalError.keyUnavailable }
        return try EnclaveApprovalKey(storedRepresentation: stored, authenticationContext: context)
    }

    /// What the node's approval key asks for when it signs; nil without a key.
    func prompt(for id: NodeID) -> ApprovalKeyPrompt? {
        _ = revision
        guard hasKey(id) else { return nil }
        guard let raw = (try? items.items.read(promptName(id))) ?? nil,
              let prompt = ApprovalKeyPrompt(rawValue: String(decoding: raw, as: UTF8.self))
        else { return .touchIDOrPassword }
        return prompt
    }

    /// Replaces the node's approval key with a new one that also allows Apple Watch (`device.approval.key.replace`):
    /// the current key signs the node's challenge (one Touch ID or password prompt), and the new key takes its place
    /// only once the node answered `replaced: true`. Until then, and whenever anything fails, the old key stays the one
    /// in use and the new one is deleted. A node with no key for this Mac registers the new one as a first key (a
    /// person approves it in the web console). An earlier attempt whose answer never came is settled first.
    func replace(for node: Node, via transport: any NodeTransport,
                 waitingForConsole: (String) -> Void) async throws -> ApprovalKeyReplacement.Outcome {
        let id = node.id
        guard items.role == .owner else { throw CredentialOwnershipError.notOwner(operation: "replace an approval key") }
        guard let context = Self.context(for: node) else { throw DeviceApprovalError.keyUnavailable }
        let prompt = newPrompt
        let key = try EnclaveApprovalKey.create(prompt: prompt)
        let new = NewApprovalKey(signer: key, stored: key.storedRepresentation, prompt: prompt)
        let slot = KeySlot(items: items, key: name(id), prompt: promptName(id), stagedKey: stagedName(id),
                           stagedPrompt: stagedPromptName(id))
        var outcome = ApprovalKeyReplacement.Outcome.noCurrentKey
        if let stored = try items.read(name(id)) {
            let current = try EnclaveApprovalKey(storedRepresentation: stored)
            let staged = ((try? items.read(stagedName(id))) ?? nil).flatMap { try? EnclaveApprovalKey(storedRepresentation: $0) }
            outcome = try await ApprovalKeyReplacement.replace(current: current, with: new, staged: staged,
                                                               context: context, via: transport, slot: slot)
        }
        if case .noCurrentKey = outcome {
            outcome = try await ApprovalKeyReplacement.start(new, via: transport, slot: slot)
            while case .waitingForConsole(let approvalID) = outcome {
                waitingForConsole(approvalID)
                try await Task.sleep(for: .seconds(2))
                outcome = try await ApprovalKeyReplacement.finish(approvalID, new: new, via: transport, slot: slot)
            }
        }
        if case .replaced = outcome { markRegistered(id) }
        return outcome
    }

    /// The keychain items a replacement moves one node's key between.
    private struct KeySlot: ApprovalKeySlot {
        let items: LeasedAccountItems
        let key, prompt, stagedKey, stagedPrompt: String
        var operation = "replace an approval key"

        func stage(_ stored: Data, prompt staged: ApprovalKeyPrompt) throws {
            try items.write(stagedKey, stored, operation: operation)
            try items.write(stagedPrompt, Data(staged.rawValue.utf8), operation: operation)
        }

        func promote() throws {
            guard let stored = try items.read(stagedKey) else { throw DeviceApprovalError.keyUnavailable }
            let staged = try items.read(stagedPrompt) ?? Data(ApprovalKeyPrompt.touchIDWatchOrPassword.rawValue.utf8)
            // The new key is written over the item the old one was in: from here on it is the only one.
            try items.write(key, stored, operation: operation)
            try items.write(prompt, staged, operation: operation)
            try discardStaged()
        }

        func discardStaged() throws {
            try items.delete(stagedKey, operation: operation)
            try items.delete(stagedPrompt, operation: operation)
        }
    }

    /// Set Up Approvals on This Mac (``ApprovalKeySetup``): makes a key in the Secure Enclave, asks the node to register
    /// it (a person approves "Register this Mac's approval key" in its web console; `waitingForConsole` says so once)
    /// and stores it only once the node took it. New keys ask for Touch ID, Apple Watch or the password. With
    /// `waitForConsole` false (a key backup setting one up in passing) a node that wants its web console answers
    /// ``ApprovalKeySetup/Outcome/consoleApprovalNeeded`` at once and nothing is stored.
    func setUp(on node: Node, via transport: any NodeTransport, waitForConsole: Bool = true,
               waitingForConsole: (String) -> Void) async throws -> ApprovalKeySetup.Outcome {
        let id = node.id
        guard items.role == .owner else { throw CredentialOwnershipError.notOwner(operation: "make an approval key") }
        let prompt = newPrompt
        let key = try EnclaveApprovalKey.create(prompt: prompt)
        let new = NewApprovalKey(signer: key, stored: key.storedRepresentation, prompt: prompt)
        let slot = KeySlot(items: items, key: name(id), prompt: promptName(id), stagedKey: stagedName(id),
                           stagedPrompt: stagedPromptName(id), operation: "set up approvals")
        let outcome = try await ApprovalKeySetup.register(new, via: transport, slot: slot,
                                                          waitForConsole: waitForConsole) { _ in
            waitingForConsole(ApprovalKeySetup.waiting(node: node.displayName))
        }
        if outcome == .registered { markRegistered(id) }
        return outcome
    }

    func hasKey(_ id: NodeID) -> Bool {
        _ = revision
        return ((try? items.items.read(name(id))) ?? nil) != nil
    }

    func markRegistered(_ id: NodeID) {
        registered.insert(id)
        revision += 1
    }

    func isRegistered(_ id: NodeID) -> Bool { registered.contains(id) }

    /// What this Mac knows about a paired node that the approval payload must name.
    static func context(for node: Node) -> ApprovalContext? {
        guard case .paired(let pin, let deviceID, _) = node.pairing, let nodeID = node.serverNodeID,
              let device = hex(deviceID), device.count == 32 else { return nil }
        return ApprovalContext(nodeID: nodeID, serverSPKISHA256: pin, deviceSPKISHA256: device)
    }

    private static func hex(_ text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var out = Data()
        var i = text.startIndex
        while i < text.endIndex {
            let j = text.index(i, offsetBy: 2)
            guard let b = UInt8(text[i ..< j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }
}
