import SwiftUI
import VHCore
import VHNodes

/// **Set Up Approvals on This Mac…** for a node that has no approval key from this Mac (``ApprovalKeySetup``): a key is
/// made in the Secure Enclave and registered once a person approves it in the node's web console. Shown on the node's
/// Devices › This Mac and in Pair Another Device; nothing shows once the key is here, except how the last attempt went.
struct ApprovalKeySetupOffer: View {
    var node: Node

    @Environment(AppModel.self) private var model
    @State private var settingUp = false
    @State private var note: String?
    @State private var noteIsError = false

    var body: some View {
        let missing = model.approvals.map { !$0.hasKey(node.id) } ?? false
        if (missing && isPaired) || note != nil {
            // No vertical fixedSize on these texts: on the Devices page, which doesn't scroll, it made the window's
            // minimum height thousands of points and blanked the window (issue #156, `fillsDetailColumn`).
            VStack(alignment: .leading, spacing: 4) {
                if missing {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Button(settingUp ? "Setting Up…" : ApprovalKeySetup.action) { Task { await setUp() } }
                            .controlSize(.small)
                            .disabled(settingUp || !model.isCredentialOwner || model.transport(for: node.id) == nil)
                            .help(model.isCredentialOwner
                                  ? ApprovalKeySetup.explanation(node: node.displayName)
                                  : "Another Vaulthalla process manages this Mac's keys.")
                        if settingUp { ProgressView().controlSize(.mini) }
                    }
                    Text(ApprovalKeySetup.explanation(node: node.displayName))
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
                if let note {
                    Text(note)
                        .font(.secondaryText)
                        .foregroundStyle(noteIsError ? StatusTone.warn.color : Color.fgMuted)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var isPaired: Bool {
        if case .paired = node.pairing { true } else { false }
    }

    private func setUp() async {
        guard let approvals = model.approvals, let transport = model.transport(for: node.id) else { return }
        settingUp = true
        defer { settingUp = false }
        note = nil
        noteIsError = false
        let name = node.displayName
        do {
            let outcome = try await approvals.setUp(on: node, via: transport) { waiting in note = waiting }
            switch outcome {
            case .registered:
                note = "Done. Approvals on this Mac for \(name) now ask for Touch ID, your Apple Watch or your Mac's password."
            case .refused(let words):
                note = "\(name) didn't take this Mac's approval key: \(words)"
                noteIsError = true
            case .notApproved(let state):
                note = "The approval in \(name)'s web console was \(state), so nothing was set up. Try again to ask once more."
                noteIsError = true
            case .consoleApprovalNeeded:
                note = ApprovalKeySetup.waiting(node: name)
                noteIsError = true
            }
        } catch is CancellationError {
            note = nil
        } catch {
            note = "Approvals weren't set up (\(error.localizedDescription))."
            noteIsError = true
        }
    }
}
