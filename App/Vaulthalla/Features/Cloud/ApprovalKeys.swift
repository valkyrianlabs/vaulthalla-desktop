import AppKit
import CryptoKit
import Foundation
import VHCloud
import VHContract
import VHCore
import VHNodes

/// This Mac's approval keys, one per node (server #361): Secure Enclave P-256 signing keys whose data representations
/// live in the account's app-only keychain items (`approval-key.<node id>`), written only by the credential owner.
/// Beside each, `approval-key-prompt.<node id>` records what its signatures ask for (``ApprovalKeyPrompt``): a key
/// without that record was made before Apple Watch approval and asks for Touch ID or the password.
@MainActor
final class ApprovalKeys {
    private let items: LeasedAccountItems
    private var registered: Set<NodeID> = []

    init(items: LeasedAccountItems) { self.items = items }

    private func name(_ id: NodeID) -> String { "approval-key.\(id.rawValue)" }
    private func promptName(_ id: NodeID) -> String { "approval-key-prompt.\(id.rawValue)" }

    /// What a new key asks for: Touch ID, Apple Watch or the password in a signed build.
    private var newPrompt: ApprovalKeyPrompt {
        AccountKeychain.accessGroup() != nil ? .touchIDWatchOrPassword : .none
    }

    /// The node's approval key; `create` makes one when there is none.
    func signer(for id: NodeID, create: Bool = false) throws -> any ApprovalSigner {
        if let stored = try items.items.read(name(id)) {
            return try EnclaveApprovalKey(storedRepresentation: stored)
        }
        guard create else { throw DeviceApprovalError.keyUnavailable }
        guard items.role == .owner else { throw CredentialOwnershipError.notOwner(operation: "make an approval key") }
        let prompt = newPrompt
        let key = try EnclaveApprovalKey.create(prompt: prompt)
        try store(key.storedRepresentation, prompt: prompt, for: id)
        return key
    }

    /// What the node's approval key asks for when it signs; nil without a key.
    func prompt(for id: NodeID) -> ApprovalKeyPrompt? {
        guard hasKey(id) else { return nil }
        guard let raw = (try? items.items.read(promptName(id))) ?? nil,
              let prompt = ApprovalKeyPrompt(rawValue: String(decoding: raw, as: UTF8.self))
        else { return .touchIDOrPassword }
        return prompt
    }

    private func store(_ key: Data, prompt: ApprovalKeyPrompt, for id: NodeID) throws {
        try items.items.write(name(id), key)
        try items.items.write(promptName(id), Data(prompt.rawValue.utf8))
    }

    /// Replaces the node's approval key with one that also allows Apple Watch: the new key is stored only once the
    /// node registered it (a person approves it in the web console). The old key keeps working until then, and for
    /// good when the node refuses (today's nodes keep one key per device).
    func replace(for id: NodeID, via transport: any NodeTransport,
                 waitingForConsole: (String) -> Void) async throws -> ApprovalKeyReplacement.Outcome {
        guard items.role == .owner else { throw CredentialOwnershipError.notOwner(operation: "replace an approval key") }
        let prompt = newPrompt
        let key = try EnclaveApprovalKey.create(prompt: prompt)
        let save: (Data, ApprovalKeyPrompt) throws -> Void = { [self] data, prompt in
            try store(data, prompt: prompt, for: id)
        }
        var outcome = try await ApprovalKeyReplacement.start(key, stored: key.storedRepresentation, prompt: prompt,
                                                             via: transport, store: save)
        while case .waitingForConsole(let approvalID) = outcome {
            waitingForConsole(approvalID)
            try await Task.sleep(for: .seconds(2))
            outcome = try await ApprovalKeyReplacement.finish(approvalID, key: key, stored: key.storedRepresentation,
                                                              prompt: prompt, via: transport, store: save)
        }
        if case .replaced = outcome { markRegistered(id) }
        return outcome
    }

    func hasKey(_ id: NodeID) -> Bool { ((try? items.items.read(name(id))) ?? nil) != nil }
    func markRegistered(_ id: NodeID) { registered.insert(id) }
    func isRegistered(_ id: NodeID) -> Bool { registered.contains(id) }

    func forgetAll() {
        registered = []
    }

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

/// Prints the recovery code on one page with its fingerprint and what it is for.
enum RecoveryCodePrinter {
    static func print(code: String, fingerprint: String) {
        let text = NSMutableAttributedString()
        let title: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 18)]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
        let mono: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 20, weight: .semibold)]
        text.append(NSAttributedString(string: "Vaulthalla Cloud recovery key\n\n", attributes: title))
        text.append(NSAttributedString(string: "\(code)\n\n", attributes: mono))
        text.append(NSAttributedString(string: "Fingerprint: \(fingerprint)\n\n", attributes: body))
        text.append(NSAttributedString(string: "With this recovery key, your files can be recovered even if you lose every device and Vaulthalla Cloud is unavailable. Nobody else has a copy. Keep it like a house key: whoever has it and reaches your storage can open your vaults.\n", attributes: body))
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 468, height: 648))
        view.textStorage?.setAttributedString(text)
        let operation = NSPrintOperation(view: view)
        operation.jobTitle = "Vaulthalla recovery key"
        operation.run()
    }
}
