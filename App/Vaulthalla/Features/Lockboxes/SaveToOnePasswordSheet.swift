import SwiftUI
import VHKeyBackup
import VHNodes
import VHOnePassword

/// What "Save to 1Password…" needs from the app: the account set in Settings → 1Password (shared with Recovery Keys)
/// and the helper that writes items. An empty account means 1Password isn't set up.
struct LockboxOnePasswordAccess {
    var account: String
    var writer: (any OnePasswordItemWriter)?

    var isConfigured: Bool { !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && writer != nil }
}

/// After a save: delete the sealed answer from the server (the open sheet's purge), or keep it there.
enum LockboxSavedNextStep {
    case deleteFromServer
    case keepOnServer
}

/// Saves an opened lockbox as a regular 1Password item (`LockboxOnePasswordDraft`): the account, a vault (the last
/// one used with this account first), an editable title and a preview of where each value goes, values concealed.
/// On success it offers deleting the answer from the server as the next step; on failure it shows 1Password's message
/// and the open sheet keeps the answers.
struct SaveToOnePasswordSheet: View {
    var opened: OpenedLockbox
    var nodeName: String
    var access: LockboxOnePasswordAccess
    var onDone: (LockboxSavedNextStep) -> Void

    private enum Phase {
        case notSetUp
        case loading
        case failedToLoad(String)
        case ready([OnePasswordVaultSummary])
        case saved(OnePasswordCreatedItem, vault: String)
    }

    @State private var phase = Phase.loading
    private let draft: LockboxOnePasswordDraft
    @State private var vaultID: String?
    @State private var title: String
    @State private var saving = false
    @State private var saveProblem: String?
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss

    init(opened: OpenedLockbox, nodeName: String, access: LockboxOnePasswordAccess,
         onDone: @escaping (LockboxSavedNextStep) -> Void) {
        self.opened = opened
        self.nodeName = nodeName
        self.access = access
        self.onDone = onDone
        let draft = LockboxOnePasswordDraft(opened)
        self.draft = draft
        _title = State(initialValue: draft.defaultTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Save to 1Password")
                .font(.title3.weight(.semibold))
            content
            footer
        }
        .padding(22)
        .frame(width: 520)
        .interactiveDismissDisabled(saving)
        .task(id: attempt) { await load() }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .notSetUp:
            Callout(tone: .info, systemImage: "lock.shield") {
                Text(LockboxCopy.onePasswordNotSetUp).fontWeight(.semibold)
                Text(LockboxCopy.onePasswordNotSetUpDetail)
                SettingsLink { Text("Set Up 1Password…") }
                    .padding(.top, 4)
            }
        case .loading:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(LockboxCopy.onePasswordConnecting)
                    .foregroundStyle(.fgSubtle)
            }
            .frame(maxWidth: .infinity, minHeight: 120)
        case .failedToLoad(let message):
            Callout(tone: .warn, systemImage: "exclamationmark.lock") {
                Text("1Password couldn't be reached").fontWeight(.semibold)
                Text(message)
                SettingsLink { Text("1Password Settings…") }
                    .padding(.top, 4)
            }
        case .ready(let vaults):
            form(vaults)
        case .saved(let item, let vault):
            Callout(tone: .ok, systemImage: "checkmark.circle") {
                Text(LockboxCopy.savedToOnePassword(title: item.title, vault: vault)).fontWeight(.semibold)
                Text(LockboxCopy.savedNextStep(node: nodeName))
            }
        }
    }

    private func form(_ vaults: [OnePasswordVaultSummary]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Section {
                    LabeledContent("Account", value: access.account)
                    if vaults.isEmpty {
                        Text(LockboxCopy.onePasswordNoVaults)
                            .foregroundStyle(.fgSubtle)
                    } else {
                        Picker("Vault", selection: $vaultID) {
                            ForEach(vaults) { vault in
                                Text(vault.title).tag(Optional(vault.id))
                            }
                        }
                    }
                    TextField("Title", text: $title, prompt: Text(draft.defaultTitle))
                    LabeledContent("Category", value: draft.category.title)
                } footer: {
                    Text(LockboxCopy.onePasswordReadOnlyHint)
                        .foregroundStyle(.fgSubtle)
                }
                Section {
                    ForEach(draft.entries) { entry in
                        LabeledContent {
                            HStack(spacing: 8) {
                                Text(LockboxCopy.concealed)
                                    .font(.body.monospaced())
                                    .foregroundStyle(.fgSubtle)
                                Text(entry.destination.title)
                                    .frame(minWidth: 96, alignment: .trailing)
                            }
                        } label: {
                            Text(entry.label)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(entry.label) goes to \(entry.destination.title), value hidden")
                    }
                } header: {
                    Text("What goes where")
                } footer: {
                    Text(LockboxCopy.onePasswordPreviewFooter)
                        .foregroundStyle(.fgSubtle)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 260, idealHeight: 380, maxHeight: 460)

            if let saveProblem {
                Callout(tone: .warn, systemImage: "exclamationmark.circle") {
                    Text("Not saved").fontWeight(.semibold)
                    Text(saveProblem)
                }
            }
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        HStack {
            if saving { ProgressView().controlSize(.small) }
            Spacer()
            switch phase {
            case .saved:
                Button(LockboxCopy.keepOnServer) { finish(.keepOnServer) }
                    .keyboardShortcut(.cancelAction)
                Button(LockboxCopy.purgeConfirm, role: .destructive) { finish(.deleteFromServer) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            case .ready:
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            case .failedToLoad:
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Try Again") { attempt += 1 }
                    .keyboardShortcut(.defaultAction)
            case .notSetUp, .loading:
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private var canSave: Bool {
        !saving && vaultID != nil && !draft.isEmpty
    }

    // MARK: Actions

    private func load() async {
        guard access.isConfigured, let writer = access.writer else {
            phase = .notSetUp
            return
        }
        phase = .loading
        do {
            _ = try await writer.checkAccount(access.account)
            let vaults = try await writer.listVaults()
            if vaultID == nil || !vaults.contains(where: { $0.id == vaultID }) {
                vaultID = LockboxOnePasswordVaultChoice.initial(
                    vaults, remembered: LockboxOnePasswordVaultChoice.remembered(account: access.account))
            }
            phase = .ready(vaults)
        } catch {
            phase = .failedToLoad(KeyBackupWords.onePassword(error))
        }
    }

    private func save() async {
        guard case .ready(let vaults) = phase, let writer = access.writer, let vaultID,
              let vault = vaults.first(where: { $0.id == vaultID }) else { return }
        saveProblem = nil
        saving = true
        defer { saving = false }
        do {
            let created = try await writer.createItem(draft.item(vaultID: vaultID, title: title))
            LockboxOnePasswordVaultChoice.remember(vaultID, account: access.account)
            phase = .saved(created, vault: vault.title)
        } catch {
            saveProblem = KeyBackupWords.onePassword(error)
        }
    }

    private func finish(_ next: LockboxSavedNextStep) {
        dismiss()
        onDone(next)
    }
}
