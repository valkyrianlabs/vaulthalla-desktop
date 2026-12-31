import AppKit
import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// One save of the email settings as view state (``EmailCommands``).
@MainActor
@Observable
final class EmailSaver {
    private(set) var isRunning = false
    private(set) var failure: EmailCommands.Outcome?

    /// Whether it was saved.
    func save(_ change: EmailChange, on node: Node, model: AppModel, queries: NodeQueries) async -> Bool {
        guard !isRunning else { return false }
        guard let transport = model.transport(for: node.id) else {
            failure = .refused(.disconnected)
            return false
        }
        isRunning = true
        failure = nil
        defer { isRunning = false }
        let outcome = await EmailCommands(transport).save(change)
        switch outcome {
        case .saved, .keyRefused:
            queries.invalidate(prefix: "email")
            // Share links and lockboxes read the console's address from the settings.
            queries.invalidate(prefix: "settings")
        case .refused, .needsConsole: break
        }
        if outcome == .saved { return true }
        failure = outcome
        return false
    }
}

/// Under an email form: why it wasn't saved.
struct EmailSaveFailure: View {
    var failure: EmailCommands.Outcome?

    var body: some View {
        switch failure {
        case nil, .saved: EmptyView()
        case .refused(let error): MutationError(error: error)
        case .needsConsole:
            Callout(tone: .warn, systemImage: "hand.raised") {
                Text("The server wants this confirmed in its own web console, so nothing was changed.").fontWeight(.semibold)
                Text("Change it under Notifications there.").foregroundStyle(.fgMuted)
            }
        case .keyRefused(let error):
            Callout(tone: .danger, systemImage: "key.slash") {
                Text("The settings are saved, but the key isn't").fontWeight(.semibold)
                Text(error.message).foregroundStyle(.fgMuted)
            }
        }
    }
}

/// Cancel and Save, for both email sheets.
struct EmailSheetButtons: View {
    var saver: EmailSaver
    var canSave: Bool
    var save: () async -> Bool

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            if saver.isRunning {
                ProgressView().controlSize(.small)
                Text("Saving…").font(.secondaryText).foregroundStyle(.fgSubtle)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(saver.isRunning)
            Button("Save") { Task { if await save() { dismiss() } } }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSave || saver.isRunning)
        }
    }
}

/// A server that shows a Mac its email settings and lets it change them only in the web console.
struct EmailConsoleNote: View {
    /// The console's address, when the server knows it.
    var consoleURL: String?

    var body: some View {
        Callout(tone: .info, systemImage: "lock.laptopcomputer") {
            Text("This server lets a Mac see its email settings and send a test. To change them, use Notifications in its web console.")
            if let url = EmailStatus.consolePage(consoleURL) {
                Button("Open Notifications", systemImage: "arrow.up.forward.square") { NSWorkspace.shared.open(url) }
                    .padding(.top, 4)
            }
        }
    }
}
