import SwiftUI
import VHContract
import VHNodes
import VHTransport

/// Vault Settings › Server Space, for an S3 vault on a node that can keep and free files: how much of the vault is on
/// the server's disk, the job that runs, and the most the vault may take there. Which files stay is chosen in Files.
struct ServerSpaceSettings: View {
    var vault: WsModel.Vault
    var queries: NodeQueries
    var status: WsModel.FsLocalStatus
    var editable: SettingAvailability
    /// Kept by the sheet, like the other tabs' edits.
    @Binding var draft: ServerSpaceLimitDraft
    var update: NodeMutation<Ws.Storage.Vault.Update>
    @State private var savingNewEntries = false
    @State private var newEntriesError: String?
    @State private var askingArchived = false

    var body: some View {
        let usage = ServerSpaceUsage(status)
        let hybrid = HybridSpace(status)
        Form {
            if usage.neverFrees, hybrid == nil {
                Section("Space on this server") {
                    Text(usage.nothingCanGo ?? "").foregroundStyle(.fgMuted).textSelection(.enabled)
                }
            } else {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(usage.headline).foregroundStyle(.fg)
                            Spacer()
                            Text(usage.filesText).foregroundStyle(.fgSubtle).monospacedDigit()
                        }
                        ProgressView(value: usage.share)
                            .progressViewStyle(.linear)
                            .tint(Color.accentFill)
                            .accessibilityLabel("Part of the vault that is on the server")
                            .accessibilityValue(usage.share.formatted(.percent.precision(.fractionLength(0))))
                    }
                    if let kept = usage.keptText { Text(kept).foregroundStyle(.fgMuted) }
                    if let reason = usage.nothingCanGo, hybrid == nil {
                        Callout(tone: .info, systemImage: "info.circle") { Text(reason) }
                    }
                } header: {
                    Text("Space on this server")
                } footer: {
                    SettingFooter(text: hybrid != nil
                        ? "What is stored in the cloud is in the vault's buckets only. Opening a file downloads it to the server. Choose Store on Disk or Store in Cloud on a file or folder at the top of the vault in Files."
                        : "Files that leave the server's disk stay in the vault's buckets. Opening one downloads it to the server again. Choose Keep on Server or Free Server Space on a file or folder in Files.")
                }
            }
            if let job = queries.serverJob(vaultID: vault.id) {
                Section("Running now") {
                    ServerSpaceRunningJob(job: job, vaultID: vault.id, queries: queries, canStop: editable.isAvailable)
                }
            }
            // A limit left from before can still be removed where it does nothing.
            if let hybrid {
                stored(hybrid)
            } else if !usage.neverFrees || draft.hasLimit { limit(freesNothing: usage.neverFrees) }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .watchingServerJob(vaultID: vault.id, queries: queries)
    }

    // MARK: Hybrid

    @ViewBuilder
    private func stored(_ hybrid: HybridSpace) -> some View {
        if let leaving = hybrid.leavingText {
            Section("Still to leave the server") {
                Text(leaving).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
                ServerSpaceStays(stays: hybrid.stays, title: "For now they stay")
                if let at = hybrid.checkedAt.flatMap({ Format.date(iso: $0) }) {
                    Text("Last checked \(Format.relative(at))").font(.caption).foregroundStyle(.fgSubtle)
                }
            }
        }
        Section {
            if let unavailable = hybrid.unavailable {
                Callout(tone: .warn, systemImage: "exclamationmark.triangle") { Text(unavailable) }
            }
            if let reason = editable.reason {
                Callout(tone: .info, systemImage: "lock") { Text(reason) }
            }
            Picker(HybridSpace.newEntriesTitle, selection: Binding(get: { hybrid.newEntries }, set: { place in
                if let place { Task { await store(place) } }
            })) {
                ForEach(HybridSpace.Where.allCases, id: \.self) { Text(HybridSpace.title($0)).tag(Optional($0)) }
            }
            .disabled(!editable.isAvailable || savingNewEntries)
            if let newEntriesError {
                Callout(tone: .danger, systemImage: "exclamationmark.circle") { Text(newEntriesError).textSelection(.enabled) }
            }
        } footer: {
            SettingFooter(text: HybridSpace.newEntriesText)
        }
        .confirmationDialog(HybridSpace.archivedTitle, isPresented: $askingArchived) {
            Button(HybridSpace.title(.cloud)) { Task { await store(.cloud, archivedOk: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(HybridSpace.archivedText)
        }
    }

    private func store(_ place: HybridSpace.Where, archivedOk: Bool = false) async {
        savingNewEntries = true
        newEntriesError = nil
        defer { savingNewEntries = false }
        switch await HybridSpace.store(newEntries: place, archivedOk: archivedOk, vaultID: vault.id, on: queries) {
        case .done: break
        case .asksArchived: askingArchived = true
        case .refused(let text): newEntriesError = text
        }
    }

    // MARK: Limit

    @ViewBuilder
    private func limit(freesNothing: Bool) -> some View {
        let state = ServerSpaceLimit(status)
        Section {
            if let reason = editable.reason {
                Callout(tone: .info, systemImage: "lock") { Text(reason) }
            }
            LabeledContent("Most it may take") {
                HStack(spacing: 6) {
                    TextField("Most it may take", text: $draft.amount, prompt: Text("No limit"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 120)
                        .onSubmit(save)
                    Picker("Unit", selection: $draft.unit) {
                        ForEach(ByteUnit.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Unit of the limit")
                }
            }
            .disabled(!editable.isAvailable || update.isRunning || freesNothing)
            if editable.isAvailable {
                HStack(spacing: 8) {
                    if update.isRunning { ProgressView().controlSize(.small) }
                    Spacer()
                    if draft.hasLimit {
                        Button("Remove Limit") { Task { await send(ServerSpaceLimitDraft.removal(vaultID: vault.id)) } }
                    }
                    if !freesNothing {
                        Button(draft.hasLimit ? "Change Limit" : "Set Limit", action: save)
                            .buttonStyle(.borderedProminent)
                            .disabled(draft.payload(vaultID: vault.id) == nil)
                    }
                }
                .disabled(update.isRunning)
            }
            if let error = update.error { MutationError(error: error) }
            check(state)
        } header: {
            Text("Limit")
        } footer: {
            SettingFooter(problem: draft.isChanged ? draft.problem : nil, text: ServerSpaceLimit.explanation)
        }
    }

    @ViewBuilder
    private func check(_ state: ServerSpaceLimit) -> some View {
        if let text = state.text {
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .foregroundStyle(isUnmet(state) ? StatusTone.warn.color : .fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if let at = status.checked.flatMap({ Format.date(iso: $0.at) }) {
                    Text("Last checked \(Format.relative(at))")
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                        .help(at.formatted(date: .complete, time: .standard))
                }
            }
        }
        if case .unmet(_, let stays) = state { ServerSpaceStays(stays: stays, title: "Has to stay") }
    }

    private func isUnmet(_ state: ServerSpaceLimit) -> Bool {
        if case .unmet = state { true } else { false }
    }

    private func save() {
        guard let payload = draft.payload(vaultID: vault.id) else { return }
        Task { await send(payload) }
    }

    private func send(_ payload: ServerSpaceLimitDraft.Payload) async {
        guard let answer = await update.run(payload) else { return }
        draft = ServerSpaceLimitDraft(limit: answer.vault.localLimitBytes?.wrapped)
    }
}
