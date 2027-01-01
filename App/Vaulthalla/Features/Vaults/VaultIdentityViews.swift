import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

// The vault side of identity checks (the server's design/core/identity-gates.md): the lock state wherever a protected
// vault shows, the prompt in place of a locked vault's contents, and the vault's own Identity check settings. Nothing
// here shows on a node without `auth.identity_check`, or for a vault that doesn't ask for a check.

/// "Locked" or "Unlocked for 8 more minutes", with its lock; nothing for an unprotected vault.
struct VaultLockBadge: View {
    var state: VaultLockState
    var compact = false

    var body: some View {
        if state.isProtected {
            Label(compact ? (state.isLocked ? "Locked" : "Unlocked") : state.label, systemImage: state.systemImage)
                .font(.secondaryText)
                .foregroundStyle(state.isLocked ? StatusTone.warn.color : Color.fgSubtle)
                .lineLimit(1)
                .help(state.isLocked
                      ? "This vault needs an identity check before its files open."
                      : "This vault needs an identity check; this Mac passed one. It locks again after a while unused, when Vaulthalla locks, or with Lock Now.")
        }
    }
}

/// What a locked vault shows in place of its contents: why, the last notice (a dismissed prompt, a pause), and
/// Unlock…, which runs the node's identity check (one Touch ID, Apple Watch or password prompt).
struct VaultLockedPrompt: View {
    var node: Node
    var vaultID: Int64
    var vaultName: String
    /// Why the last attempt to open it didn't (a refusal's own words), when there was one.
    var reason: String?
    var onUnlocked: () -> Void = {}

    @Environment(AppModel.self) private var model

    var body: some View {
        let checks = model.identityChecks
        let checking = checks.isChecking(node.id)
        let notice = checks.notices[node.id] ?? reason
        EmptyState("\(vaultName) is locked", systemImage: "lock.shield",
                   message: "This vault asks for an identity check before its files open. One check opens every protected vault on \(node.displayName) for a while; cancelling just keeps it locked.") {
            VStack(spacing: 10) {
                Button {
                    Task {
                        if await checks.verify(on: node.id, vaultID: vaultID).isVerified { onUnlocked() }
                    }
                } label: {
                    if checking {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Unlock…", systemImage: "touchid")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(checking)
                if let notice {
                    Text(notice)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 380)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A protected, unlocked vault's thin bar: time left and Lock Now (which locks every protected vault on the node).
struct VaultUnlockedBar: View {
    var node: Node
    var state: VaultLockState

    @Environment(AppModel.self) private var model

    var body: some View {
        if case .unlocked = state {
            HStack(spacing: 8) {
                VaultLockBadge(state: state)
                Spacer(minLength: 8)
                Button("Lock Now", systemImage: "lock") { model.identityChecks.lockNow(on: node.id) }
                    .controlSize(.small)
                    .help("End this Mac's identity check on \(node.displayName): every protected vault there locks.")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(.surface2)
        }
    }
}

/// The inspector's Identity check section: the lock state, Unlock… or Lock Now, and the vault's settings.
struct VaultIdentitySection: View {
    var vault: WsModel.Vault
    var node: Node
    var queries: NodeQueries

    @Environment(AppModel.self) private var model
    @State private var editing = false

    var body: some View {
        let check = vault.identityCheck
        let state = model.identityChecks.lockState(check, on: node.id)
        VStack(alignment: .leading, spacing: 8) {
            if let check, check.required {
                HStack(spacing: 8) {
                    VaultLockBadge(state: state)
                    Spacer(minLength: 8)
                    if state.isLocked {
                        Button("Unlock…", systemImage: "touchid") {
                            Task { await model.identityChecks.verify(on: node.id, vaultID: vault.id) }
                        }
                        .disabled(model.identityChecks.isChecking(node.id))
                    } else {
                        Button("Lock Now", systemImage: "lock") { model.identityChecks.lockNow(on: node.id) }
                    }
                }
                .controlSize(.small)
                Text(check.by == WsModel.VaultIdentityCheck.By.node
                     ? "Every vault on \(node.displayName) asks for one (the node's setting)."
                     : "This vault asks for one before its files open.")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
                if check.allowS3 || check.allowShares {
                    Label(Self.bypasses(check), systemImage: "exclamationmark.triangle")
                        .font(.secondaryText)
                        .foregroundStyle(StatusTone.warn.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice = model.identityChecks.notices[node.id] {
                    Text(notice)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Off. Turn it on to ask for Touch ID, your Apple Watch or your Mac's password before this vault's files open, and to keep AI agents out of it.")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Identity Check Settings…") { editing = true }
                .controlSize(.small)
        }
        .vaulthallaSheet(isPresented: $editing) {
            VaultIdentitySheet(vault: vault, node: node, queries: queries)
                .environment(queries)
        }
        #if DEBUG
        .task {
            if UserDefaults.standard.string(forKey: "VHDebugIdentity") == "settings" { editing = true }
        }
        #endif
    }

    static func bypasses(_ check: WsModel.VaultIdentityCheck) -> String {
        switch (check.allowS3, check.allowShares) {
        case (true, true): "The S3 gateway and share links still reach it without an identity check."
        case (true, false): "The S3 gateway still reaches it without an identity check."
        default: "Share links still reach it without an identity check."
        }
    }
}

/// A vault's Identity check settings (`vault.identity.status`, `.set`): the switch, the S3 gateway and share-link
/// allowances each with its warning, and what turning it on cuts off. Turning it off, or allowing either on a
/// protected vault, needs this Mac's identity check on the node (asked for then, one prompt).
struct VaultIdentitySheet: View {
    var vault: WsModel.Vault
    var node: Node

    private let status: NodeQuery<Ws.Vault.Identity.Status>
    private let buckets: NodeQuery<Ws.S3.Gateway.Buckets.List>
    @State private var set: NodeMutation<Ws.Vault.Identity.Set>
    @State private var required: Bool?
    @State private var allowS3 = false
    @State private var allowShares = false
    @State private var answer: WsModel.VaultIdentityAnswer?
    @Environment(\.dismiss) private var dismiss

    init(vault: WsModel.Vault, node: Node, queries: NodeQueries) {
        self.vault = vault
        self.node = node
        status = queries.query(Ws.Vault.Identity.Status.self, .init(vaultID: vault.id))
        buckets = queries.query(Ws.S3.Gateway.Buckets.List.self)
        _set = State(initialValue: NodeMutation(Ws.Vault.Identity.Set.self, on: queries,
                                                invalidating: ["storage.vault", "vault.identity", "s3.gateway", "share"]))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                switch status.state {
                case .idle, .loading:
                    ProgressView().controlSize(.small)
                case .failed(let error):
                    InlineProblem(error: error, subject: "this vault's identity check")
                case .loaded(let current, _):
                    settings(current.identityCheck)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            MutationError(error: set.error)
                .padding(.horizontal, 20)

            HStack {
                Spacer()
                Button(answer == nil ? "Cancel" : "Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!changed || set.isRunning)
            }
            .padding(20)
        }
        .frame(width: 520)
        .frame(minHeight: 420)
        .observing(status)
        .observing(buckets)
        .onChange(of: status.value, initial: true) { _, value in
            guard let check = value?.identityCheck, required == nil else { return }
            required = check.by == WsModel.VaultIdentityCheck.By.vault && check.required
            allowS3 = check.allowS3
            allowShares = check.allowShares
        }
        .serverConfirmation(set, title: "Save the change?", confirmLabel: "Save")
    }

    private var current: WsModel.VaultIdentityCheck? { answer?.identityCheck ?? status.value?.identityCheck }

    private var changed: Bool {
        guard let current, let required else { return false }
        return required != (current.by == WsModel.VaultIdentityCheck.By.vault && current.required)
            || allowS3 != current.allowS3 || allowShares != current.allowShares
    }

    private var protected: Bool { required == true || current?.by == WsModel.VaultIdentityCheck.By.node }

    @ViewBuilder
    private func settings(_ check: WsModel.VaultIdentityCheck) -> some View {
        Section {
            Toggle("Require an identity check", isOn: Binding(get: { required ?? false }, set: { required = $0 }))
            if check.by == WsModel.VaultIdentityCheck.By.node {
                Text("\(node.displayName) already protects every vault (its node-wide setting), so this vault asks either way.")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
            }
        } header: {
            Text("Identity check for “\(vault.name)”")
        } footer: {
            Text("Before this vault's files open, a person proves again who they are: on this Mac, Touch ID, your Apple Watch or your Mac's password; in the web console, a passkey or the password. One check opens every protected vault on the node for a while. Cancelling or failing never signs anyone out.")
                .foregroundStyle(.fgSubtle)
        }

        Section {
            cutOffList
        } header: {
            Text(answer == nil ? "What a protected vault cuts off" : "What this change cut off")
        }

        Section {
            Toggle("Allow the S3 gateway", isOn: $allowS3)
                .disabled(!protected)
            if allowS3, protected {
                warning(answer?.warnings?.first { $0.localizedCaseInsensitiveContains("S3") } ?? IdentityCheckCopy.s3Warning)
            }
            Toggle("Allow share links", isOn: $allowShares)
                .disabled(!protected)
            if allowShares, protected {
                warning(answer?.warnings?.first { $0.localizedCaseInsensitiveContains("share") } ?? IdentityCheckCopy.sharesWarning)
            }
        } header: {
            Text("Exceptions")
        } footer: {
            Text("The S3 gateway and share links can't ask a person, so a protected vault refuses them unless you allow them here. Allowing either, or turning the check off, asks for your identity check first.")
                .foregroundStyle(.fgSubtle)
        }
    }

    @ViewBuilder
    private var cutOffList: some View {
        if let answer {
            let cut = answer.cutOff
            if cut.s3Credentials.isEmpty, cut.shareLinks.isEmpty {
                Text("No gateway credential or share link reached this vault.")
                    .foregroundStyle(.fgSubtle)
            }
            ForEach(cut.s3Credentials, id: \.id) { credential in
                Label("S3 credential \(credential.name) (\(credential.accessKey))", systemImage: "key")
            }
            ForEach(cut.shareLinks, id: \.id) { link in
                Label("Share link \(link.name ?? link.id)", systemImage: "link")
            }
        } else {
            let bound = (buckets.value?.buckets ?? []).filter { $0.vaultID == vault.id }
            Label(bound.isEmpty ? "S3 gateway access (no bucket is bound to this vault)"
                  : "S3 gateway buckets bound to it: " + bound.map(\.bucketName).joined(separator: ", "),
                  systemImage: "cloud")
            Label("Share links on this vault: they stop working and none can be made", systemImage: "link")
            Label("AI agents (Claude, Codex, `vh mcp`, scoped devices): refused, never asked", systemImage: "sparkles")
            Label("The node's FUSE mount: the vault is hidden there", systemImage: "externaldrive")
            Text("Files already copied to Finder on a Mac stay as they are; see Settings ▸ Security.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
        }
    }

    private func warning(_ text: String) -> some View {
        Callout(tone: .warn) {
            Text(text)
                .font(.bodyText.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() async {
        guard let current, let required else { return }
        var payload = Ws.Vault.Identity.Set.Payload(vaultID: vault.id)
        if required != (current.by == WsModel.VaultIdentityCheck.By.vault && current.required) {
            payload.required = .value(required)
        }
        if allowS3 != current.allowS3 { payload.allowS3 = .value(allowS3) }
        if allowShares != current.allowShares { payload.allowShares = .value(allowShares) }
        if let result = await set.run(payload) {
            answer = result
            allowS3 = result.identityCheck.allowS3
            allowShares = result.identityCheck.allowShares
        }
    }
}
