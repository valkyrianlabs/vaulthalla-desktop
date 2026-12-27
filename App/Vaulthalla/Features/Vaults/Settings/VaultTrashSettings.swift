import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Vault Settings › Trash: how long deleted and replaced files wait before they are gone for good, and how much of the
/// server's disk they may take. Without a time of its own the vault follows the server's setting. The server asks first
/// when files get less time than now.
struct VaultTrashSettings: View {
    var queries: NodeQueries
    var editable: SettingAvailability

    private let vaultID: Int64
    private let keep: NodeQuery<Ws.Trash.Keep.Get>
    @State private var draft = ServerSpaceLimitDraft(limit: nil)
    @State private var update: NodeMutation<Ws.Trash.Keep.Set>

    init(vaultID: Int64, queries: NodeQueries, editable: SettingAvailability) {
        self.vaultID = vaultID
        self.queries = queries
        self.editable = editable
        keep = queries.query(Ws.Trash.Keep.Get.self, .init(vaultID: vaultID))
        _update = State(initialValue: NodeMutation(Ws.Trash.Keep.Set.self, on: queries, invalidating: ["trash"]))
    }

    var body: some View {
        Form {
            switch keep.state {
            case .idle, .loading: ProgressView("Loading the trash settings…").controlSize(.small)
            case .failed(let error): InlineProblem(error: error, subject: "this vault's trash settings")
            case .loaded(let answer, _):
                if let managed = answer.keep.managedBy { Text("\(managed).").foregroundStyle(.fgMuted) } else { settings(answer.keep) }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .observing(keep)
        .onChange(of: keep.value?.keep.maxBytes, initial: true) { _, bytes in draft = ServerSpaceLimitDraft(limit: bytes) }
        .serverConfirmation(update, title: "Keep less in the trash?", confirmLabel: "Change", role: .destructive)
    }

    @ViewBuilder
    private func settings(_ keep: WsModel.TrashKeep) -> some View {
        Section {
            if let reason = editable.reason { Callout(tone: .info, systemImage: "lock") { Text(reason) } }
            Picker("Keep files for", selection: Binding(get: { keep.settingSeconds }, set: { save(.init(vaultID: vaultID, seconds: $0.map { .value($0) } ?? .null)) })) {
                Text("The server's setting (\(TrashText.time(keep.serverSeconds)))").tag(Int64?.none)
                Divider()
                ForEach(TrashText.choices(least: keep.leastSeconds, now: keep.settingSeconds), id: \.self) { Text(TrashText.choice($0)).tag(Int64?.some($0)) }
            }
            .disabled(!editable.isAvailable || update.isRunning)
            if let warning = keep.warning { Callout(tone: .warn, systemImage: "exclamationmark.triangle") { Text(warning) } }
        } footer: {
            SettingFooter(text: "Deleted and replaced files wait here before they are gone for good, on this server and in every bucket."
                + (keep.leastSeconds > 0 ? " This vault keeps them for at least \(TrashText.time(keep.leastSeconds)), because syncing with its bucket can replace files too." : "")
                + (keep.bucketSeconds > keep.seconds ? " What somebody replaces or deletes in the bucket itself is kept here for \(TrashText.time(keep.bucketSeconds)), whatever you choose." : ""))
        }
        Section {
            LabeledContent("Most it may take") {
                HStack(spacing: 6) {
                    TextField("Most it may take", text: $draft.amount, prompt: Text("The server's limit"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 140)
                    Picker("Unit", selection: $draft.unit) { ForEach(ByteUnit.allCases) { Text($0.rawValue).tag($0) } }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Unit of the limit")
                }
            }
            .disabled(!editable.isAvailable || update.isRunning)
            if draft.isChanged || draft.hasLimit {
                HStack {
                    if update.isRunning { ProgressView().controlSize(.small) }
                    Spacer()
                    if draft.hasLimit { Button("Remove Limit") { save(.init(vaultID: vaultID, maxBytes: .null)) } }
                    Button("Set Limit") {
                        if let bytes = SettingsText.bytes(draft.amount, unit: draft.unit) { save(.init(vaultID: vaultID, maxBytes: .value(bytes))) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.isChanged || draft.problem != nil)
                }
                .disabled(!editable.isAvailable || update.isRunning)
            }
            MutationError(error: update.error)
        } footer: {
            SettingFooter(text: keep.limitBytes.map {
                "This vault's trash can take \(Format.bytes($0)) of the server's disk now. The oldest files go first, and a larger file isn't kept."
            } ?? "Without a size, only the server's limit for all vaults together counts.")
        }
    }

    private func save(_ payload: Ws.Trash.Keep.Set.Payload) { Task { await update.run(payload) } }
}
