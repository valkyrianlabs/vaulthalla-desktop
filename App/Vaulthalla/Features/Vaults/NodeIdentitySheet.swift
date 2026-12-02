import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// A node's identity checks (Vaults ▸ Identity Checks…): this Mac's own check there (verified, time left, paused,
/// Lock Now), and the node-wide settings a super admin changes (`settings.update` `auth.identity_check`): protect every
/// vault, and how long one check lasts without use (1 minute to 24 hours, default 10 minutes). Turning the node-wide
/// gate off asks for this Mac's identity check first.
struct NodeIdentitySheet: View {
    var node: Node

    private let settings: NodeQuery<Ws.Settings.Get>
    private let status: NodeQuery<Ws.Auth.Identity.Status>
    @State private var update: NodeMutation<Ws.Settings.Update>
    @State private var allVaults: Bool?
    @State private var idleSeconds: Int64 = 600
    @State private var saved = false
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model

    /// The idle periods offered (the node accepts 60 to 86400 seconds).
    static let periods: [(seconds: Int64, label: String)] = [
        (60, "1 minute"), (300, "5 minutes"), (600, "10 minutes"), (900, "15 minutes"), (1800, "30 minutes"),
        (3600, "1 hour"), (14400, "4 hours"), (86400, "24 hours"),
    ]

    init(node: Node, queries: NodeQueries) {
        self.node = node
        settings = queries.query(Ws.Settings.Get.self)
        status = queries.query(Ws.Auth.Identity.Status.self)
        _update = State(initialValue: NodeMutation(Ws.Settings.Update.self, on: queries,
                                                   invalidating: ["settings", "auth.identity", "storage.vault"]))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                thisMac
                nodeSettings
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            MutationError(error: update.error)
                .padding(.horizontal, 20)

            HStack {
                if saved {
                    Label("Saved", systemImage: "checkmark")
                        .foregroundStyle(.fgSubtle)
                }
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!changed || update.isRunning)
            }
            .padding(20)
        }
        .frame(width: 520)
        .observing(settings)
        .observing(status)
        .onChange(of: settings.value?.settings.auth.identityCheck, initial: true) { _, config in
            guard allVaults == nil, settings.value != nil else { return }
            allVaults = config?.allVaults ?? false
            idleSeconds = config?.idleSeconds ?? 600
        }
        .serverConfirmation(update, title: "Save the change?", confirmLabel: "Save")
    }

    @ViewBuilder
    private var thisMac: some View {
        Section {
            switch status.state {
            case .idle, .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                InlineProblem(error: error, subject: "this Mac's identity check")
            case .loaded(let value, _):
                if let paused = value.pausedFor {
                    Label(IdentityCheckCopy.paused(paused), systemImage: "pause.circle")
                        .foregroundStyle(StatusTone.warn.color)
                } else if value.verified {
                    HStack {
                        Label(IdentityCheckCopy.unlocked(remaining: value.expiresIn), systemImage: "lock.open.fill")
                        Spacer()
                        Button("Lock Now", systemImage: "lock") {
                            model.identityChecks.lockNow(on: node.id)
                            Task { await status.refresh() }
                        }
                    }
                } else {
                    HStack {
                        Label("Not verified: protected vaults are locked", systemImage: "lock.fill")
                        Spacer()
                        Button("Unlock…", systemImage: "touchid") {
                            Task {
                                await model.identityChecks.verify(on: node.id)
                                await status.refresh()
                            }
                        }
                        .disabled(!value.canVerify || model.identityChecks.isChecking(node.id))
                    }
                }
            }
        } header: {
            Text("This Mac on \(node.displayName)")
        } footer: {
            Text("This Mac answers with its approval key: Touch ID, your Apple Watch or your Mac's password. With Vaulthalla's own lock on (Settings ▸ Security), unlocking Vaulthalla answers every node at once.")
                .foregroundStyle(.fgSubtle)
        }
    }

    @ViewBuilder
    private var nodeSettings: some View {
        Section {
            switch settings.state {
            case .idle, .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                InlineProblem(error: error, subject: "the node's settings (super admins only)")
            case .loaded:
                Toggle("Protect every vault on \(node.displayName)",
                       isOn: Binding(get: { allVaults ?? false }, set: { allVaults = $0 }))
                Picker("Check lasts without use", selection: $idleSeconds) {
                    ForEach(Self.periods, id: \.seconds) { Text($0.label).tag($0.seconds) }
                    if !Self.periods.contains(where: { $0.seconds == idleSeconds }) {
                        Text(Format.duration(seconds: idleSeconds)).tag(idleSeconds)
                    }
                }
            }
        } header: {
            Text("Node-wide")
        } footer: {
            Text("Off by default. On, every vault's files on this node open only after an identity check, as if each vault asked for one; vaults can also ask on their own (a vault's Identity check settings). One check opens every protected vault for the period above, sliding with each use. Agents are always refused; the S3 gateway and share links only where a vault allows them.")
                .foregroundStyle(.fgSubtle)
        }
    }

    private var changed: Bool {
        guard let allVaults, let config = settings.value?.settings.auth else { return false }
        return allVaults != (config.identityCheck?.allVaults ?? false)
            || idleSeconds != (config.identityCheck?.idleSeconds ?? 600)
    }

    private func save() async {
        guard let allVaults, let config = settings.value?.settings.auth else { return }
        var patch = WsModel.IdentityCheckConfig.Patch()
        if allVaults != (config.identityCheck?.allVaults ?? false) { patch.allVaults = allVaults }
        if idleSeconds != (config.identityCheck?.idleSeconds ?? 600) { patch.idleSeconds = idleSeconds }
        saved = await update.run(.init(auth: .init(identityCheck: patch))) != nil
    }
}
