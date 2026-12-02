import Foundation
import VHContract
import VHTransport

/// **Set Up Approvals on This Mac**: registering this Mac's first approval key on a node (device-approvals.md,
/// "Registering a key"). The node answers the registration with a `device.trust` step-up that a person approves in its
/// web console ("Register this Mac's approval key"); this Mac polls that approval and, once given, registers again on
/// the same session. The key is stored here only once the node took it, so a refused, denied or abandoned setup leaves
/// nothing behind and the offer stays. It needs no Vaulthalla Cloud: the app offers it on a node's Devices › This Mac
/// and in Pair Another Device, and the Cloud section's button runs the same code.
public enum ApprovalKeySetup {
    /// The action, wherever it is offered.
    public static let action = "Set Up Approvals on This Mac…"

    /// What the node's web console shows the person who approves the registration.
    public static let consoleSummary = "Register this Mac's approval key"

    /// One sentence beside the action: what happens.
    public static func explanation(node: String) -> String {
        "A key is made in this Mac's Secure Enclave and you approve it once in \(node)'s web console; after that, "
            + "approvals here ask for Touch ID, your Apple Watch or your Mac's password."
    }

    /// While the node waits for the person: what to approve, and where.
    public static func waiting(node: String) -> String {
        "Approve \u{201C}\(consoleSummary)\u{201D} in \(node)'s web console."
    }

    /// Where a message that needs the key sends people (pairing approvals, AI apps' scopes).
    public static func hint(node: String = "the node") -> String {
        "Choose \(action) on \(node)'s Devices › This Mac first (you approve it once in the node's web console)."
    }

    public enum Outcome: Hashable, Sendable {
        /// The node took the key and it is stored here: approvals on this Mac for the node use it from now on.
        case registered
        /// The node refused, in its words; nothing was stored.
        case refused(String)
        /// The console approval was denied or expired (its state); nothing was stored.
        case notApproved(String)
        /// Only with `waitForConsole` false: the node wants a person's approval in its web console for this key (a
        /// Vaulthalla that doesn't let a paired Mac register its first key on its own). Nothing was requested there and
        /// nothing was stored.
        case consoleApprovalNeeded
    }

    /// Registers `new` as this Mac's approval key on the node behind `transport`, polling the console approval every
    /// `interval` (`waitingForConsole` is told once, with the approval's id) until it is given, denied or expired.
    /// With `waitForConsole` false (a key set up inline, in the middle of something else) a node that wants a console
    /// approval answers ``Outcome/consoleApprovalNeeded`` at once instead. `slot` stores the key once the node took it.
    /// Cancelling the task stops the polling and stores nothing.
    public static func register(_ new: NewApprovalKey, via transport: any NodeTransport, slot: any ApprovalKeySlot,
                                waitForConsole: Bool = true,
                                every interval: Duration = .seconds(2),
                                sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                                waitingForConsole: (_ approvalID: String) -> Void,
                                isolation: isolated (any Actor)? = #isolation) async throws -> Outcome {
        do {
            var state = try await DeviceApproval.register(new.signer, summary: consoleSummary,
                                                          requestingConsoleApproval: waitForConsole, via: transport)
            var told = false
            while case .waitingForConsole(let id) = state {
                if !told {
                    waitingForConsole(id)
                    told = true
                }
                try await sleep(interval)
                state = try await DeviceApproval.finishRegistration(id, signer: new.signer, via: transport)
            }
        } catch let error as WsError {
            if !waitForConsole, case .stepUpRequired = error { return .consoleApprovalNeeded }
            return .refused(error.message)
        } catch DeviceApprovalError.notApproved(let state) {
            return .notApproved(state)
        }
        try slot.stage(new.stored, prompt: new.prompt)
        try slot.promote()
        return .registered
    }
}
