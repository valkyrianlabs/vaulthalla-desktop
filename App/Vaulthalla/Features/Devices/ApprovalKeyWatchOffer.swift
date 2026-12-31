import SwiftUI
import VHCore
import VHNodes

/// Where this Mac's approval key on a node is described: for a key made before Apple Watch approval, a quiet offer to
/// replace it with one that also allows the Watch (`device.approval.key.replace`). The current key confirms the change
/// (one Touch ID or password prompt) and stays in use unless the node takes the new one (``ApprovalKeys``). Shows
/// nothing for a node without a key here, or whose key already allows the Watch.
struct ApprovalKeyWatchOffer: View {
    var node: Node

    @Environment(AppModel.self) private var model
    @State private var replacing = false
    @State private var note: String?

    static let explanation = "Approvals on this Mac can then be given with Apple Watch as well as Touch ID or your password."

    var body: some View {
        let prompt = model.approvals?.prompt(for: node.id)
        if prompt == .touchIDOrPassword || note != nil {
            // No vertical fixedSize on these texts: on the Devices page, which doesn't scroll, it made the window's
            // minimum height thousands of points and blanked the window (issue #156, `fillsDetailColumn`).
            VStack(alignment: .leading, spacing: 4) {
                if prompt == .touchIDOrPassword {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("This Mac's approval key on \(node.displayName) asks for Touch ID or your Mac's password.")
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                        Button(replacing ? "Replacing…" : "Allow Apple Watch Too…") { Task { await replace() } }
                            .controlSize(.small)
                            .disabled(replacing || !model.isCredentialOwner || model.transport(for: node.id) == nil)
                            .help("\(Self.explanation) You confirm the change once with Touch ID or your password; the current key stays in use unless \(node.displayName) takes the new one.")
                    }
                    Text(Self.explanation)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
                if let note {
                    Text(note)
                        .font(.secondaryText)
                        .foregroundStyle(.fgMuted)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func replace() async {
        guard let approvals = model.approvals, let transport = model.transport(for: node.id) else { return }
        replacing = true
        defer { replacing = false }
        note = nil
        let name = node.displayName
        do {
            let outcome = try await approvals.replace(for: node, via: transport) { _ in
                note = ApprovalKeySetup.waiting(node: name)
            }
            note = switch outcome {
            case .replaced: "Done. Approvals on this Mac for \(name) can now be given with Apple Watch as well as Touch ID or your password."
            case .refused(let words):
                "\(name) kept the current key: \(words) Approvals still ask for Touch ID or your Mac's password."
            case .unconfirmed:
                "\(name) didn't answer after you confirmed. The current key stays in use here; try again to find out whether \(name) took the new one."
            case .waitingForConsole, .noCurrentKey: note
            }
        } catch DeviceApprovalError.payloadMismatch {
            note = "\(name)'s request didn't name this Mac and these keys, so nothing was signed. The current key stays in use."
        } catch {
            note = "The approval key wasn't replaced (\(error.localizedDescription)). The current key stays in use."
        }
    }
}
