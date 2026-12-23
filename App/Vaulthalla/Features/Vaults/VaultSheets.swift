import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Deleting a vault the way the web console's DeleteVaultDialog does (#162): the server's plan says what happens
/// and for how long; S3 upstream data is kept unless the person chooses otherwise (with several buckets it always is:
/// the server empties only a vault's one bucket); "Delete now" needs the vault's
/// name typed. The daemon's own confirmations (`vault_upstream_key_loss`, `vault_delete_now`) come back through
/// the data layer: the typed name accepts `vault_delete_now`, and key loss is asked in the daemon's words.
/// A vault this server mirrors to a linked server also asks what happens to the copy there (`mirror_copy`: leave or
/// remove, nothing chosen for the person), when `mirror.get` says it is this server's (core) or the daemon refuses
/// with `mirror_copy_choice_required`; a copy held here can't be deleted, so the sheet says so and points to its
/// mirror (the console's DeleteVaultDialog).
struct DeleteVaultSheet: View {
    var vault: WsModel.Vault
    var node: Node
    var onDeleted: () -> Void

    private enum Step { case choose, now }

    @State private var step = Step.choose
    @State private var deleteUpstream = false
    @State private var typedName = ""
    @State private var remove: NodeMutation<Ws.Storage.Vault.Remove>
    @State private var mirrorCopy: Ws.Storage.Vault.Remove.Payload.MirrorCopy?
    @State private var mirrorChoiceRequired = false
    private let plan: NodeQuery<Ws.Storage.Vault.Remove.Plan>
    /// Whether the vault is mirrored (super admins may read it; anyone else learns it from the refusal).
    private let mirror: NodeQuery<Ws.Mirror.Get>?
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model

    init(vault: WsModel.Vault, node: Node, queries: NodeQueries, onDeleted: @escaping () -> Void) {
        self.vault = vault
        self.node = node
        self.onDeleted = onDeleted
        plan = queries.query(Ws.Storage.Vault.Remove.Plan.self, .init(id: vault.id))
        mirror = queries.supports(command: .mirrorGet) == .no ? nil
            : queries.query(Ws.Mirror.Get.self, .init(vaultID: vault.id))
        _remove = State(initialValue: NodeMutation(
            Ws.Storage.Vault.Remove.self, on: queries,
            invalidating: ["storage.vault", "stats.system.storage", "stats.vault", "vault.recovery"]))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "trash")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(StatusTone.danger.color)
                    .frame(width: 36, height: 36)
                    .background(StatusTone.danger.soft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text("Delete “\(vault.name)”?")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.fg)
            }

            switch plan.state {
            case .idle, .loading:
                ProgressView("Asking \(node.displayName) what deleting it would do…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 80)
            case .failed(let error):
                InlineProblem(error: error, subject: "deleting this vault")
            case .loaded(let response, _):
                switch step {
                case .choose: choose(response.plan)
                case .now: now(response.plan)
                }
            }

            if remove.error?.code == "several_remotes_unsupported" {
                Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                    Text("This vault is in several buckets now. Nothing was deleted. Check again what happens to them.")
                }
            } else {
                MutationError(error: remove.error)
            }

            buttons
        }
        .padding(22)
        .frame(width: 500)
        .task { await plan.refresh() }
        .task { await mirror?.refresh() }
        // The facts can change underneath (a key exported from a terminal): re-read them when the daemon asks.
        .onChange(of: remove.confirmation?.id) { _, id in
            if id != nil { Task { await plan.refresh() } }
        }
        .serverConfirmation(remove, title: "Delete “\(vault.name)” anyway?", confirmLabel: "Delete Anyway",
                            role: .destructive)
        .interactiveDismissDisabled(remove.isRunning)
    }

    // MARK: Steps

    private func choose(_ plan: WsModel.VaultRemovalPlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("It disappears now. You can restore it for \(plan.retentionWindow); then its data is purged. Its encryption key is kept for \(plan.keyRetentionWindow) either way.")
                .font(.callout)
                .foregroundStyle(.fgMuted)
                .fixedSize(horizontal: false, vertical: true)

            if plan.bucketNames.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("The data in its \(plan.bucketNames.count) buckets stays as it is:")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.fg)
                    Text(plan.bucketNames.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.fgMuted)
                        .textSelection(.enabled)
                    Text("To delete the data in one of them with the vault, first remove the other buckets from the vault, under Settings › Buckets.")
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if plan.type == WsModel.VaultRemovalPlan.TypeValue.s3 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("It's backed by S3. What about the data in \(Self.where(plan))?")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.fg)
                    Picker("Upstream data", selection: $deleteUpstream) {
                        Text("Keep the upstream data").tag(false)
                        Text("Delete the upstream data too (can't be undone)").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
            }

            mirrorSection

            if Self.keyAtRisk(plan, deleteUpstream: deletesUpstream(plan)) {
                Callout(tone: .danger, systemImage: "exclamationmark.triangle") {
                    Text("The data in \(plan.bucketNames.count > 1 ? "these buckets" : plan.bucket ?? "the bucket") can't be decrypted without this vault's key")
                        .fontWeight(.semibold)
                    Text("The key has never been exported. Export it from a terminal on the node first; it stays exportable for \(plan.keyRetentionWindow) after the deletion, then it is destroyed.")
                        .foregroundStyle(.fgMuted)
                    CommandSnippet(command: plan.exportCommand)
                        .padding(.top, 4)
                }
            } else if !plan.keyExported {
                Callout(tone: .warn, systemImage: "key") {
                    Text("No export of this vault's key has been recorded. Encrypted backups of its contents can't be read without it.")
                        .foregroundStyle(.fgMuted)
                    CommandSnippet(command: plan.exportCommand)
                        .padding(.top, 4)
                }
            }
        }
    }

    // MARK: Mirror

    private var mirrorRow: MirroredVault? { mirror?.value.map { MirroredVault($0.vault) } }

    private var mirrorDeletion: MirrorActions.Deletion {
        MirrorActions.deletion(role: mirrorRow?.role, choiceRequired: mirrorChoiceRequired)
    }

    @ViewBuilder
    private var mirrorSection: some View {
        let peer = mirrorRow?.peer.flatMap { $0.name.isEmpty ? nil : $0.name }
        switch mirrorDeletion {
        case .none:
            EmptyView()
        case .heldCopy, .orphan:
            Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                Text(mirrorDeletion == .orphan ? MirrorCopy.deleteOrphan
                    : MirrorCopy.deleteHeldCopy(peer ?? MirrorCopy.unnamedServer))
                    .foregroundStyle(.fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Button(MirrorCopy.deleteOpenMirror) {
                    dismiss()
                    model.openMirror(vault.id, on: node.id)
                }
                .buttonStyle(.link)
                .padding(.top, 2)
            }
        case .choose:
            VStack(alignment: .leading, spacing: 6) {
                MirrorChoiceCards(
                    legend: peer.map(MirrorCopy.deleteMirrorLegend) ?? MirrorCopy.deleteMirrorLegendUnknown,
                    options: [
                        .init(value: .leave, title: MirrorCopy.deleteMirrorLeave, hint: MirrorCopy.deleteMirrorLeaveHint),
                        .init(value: .remove, title: MirrorCopy.deleteMirrorRemove,
                              hint: MirrorCopy.deleteMirrorRemoveHint),
                    ],
                    selection: $mirrorCopy)
                Text(MirrorCopy.deleteMirrorReadOnly)
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Deleting waits for the mirror's facts to be settled: a held copy can't be deleted, and the core's choice must
    /// be made.
    private var mirrorBlocks: Bool {
        switch mirrorDeletion {
        case .none: false
        case .heldCopy, .orphan: true
        case .choose: mirrorCopy == nil
        }
    }

    private func now(_ plan: WsModel.VaultRemovalPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Its data is removed within moments\(deletesUpstream(plan) ? ", including the objects in the bucket," : "") and it can't be restored. Its encryption key is still kept for \(plan.keyRetentionWindow).")
                .font(.callout)
                .foregroundStyle(StatusTone.danger.color)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Type “\(vault.name)” to confirm", text: $typedName)
                .textFieldStyle(.roundedBorder)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        let ready = plan.value != nil && !remove.isRunning && !mirrorBlocks
        HStack {
            if remove.isRunning {
                ProgressView().controlSize(.small)
            }
            Spacer()
            switch step {
            case .choose:
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Delete Now…") { step = .now }
                    .disabled(!ready)
                Button("Delete", role: .destructive) { Task { await submit(now: false) } }
                    .buttonStyle(.borderedProminent)
                    .tint(StatusTone.danger.color)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
            case .now:
                Button("Back") { step = .choose; typedName = "" }
                    .keyboardShortcut(.cancelAction)
                Button("Delete Now", role: .destructive) { Task { await submit(now: true) } }
                    .buttonStyle(.borderedProminent)
                    .tint(StatusTone.danger.color)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready || typedName != vault.name)
            }
        }
    }

    private func submit(now: Bool) async {
        guard let plan = plan.value?.plan else { return }
        let payload = Ws.Storage.Vault.Remove.Payload(
            id: vault.id, now: now ? true : nil,
            deleteUpstream: plan.type == WsModel.VaultRemovalPlan.TypeValue.s3 ? .value(deletesUpstream(plan)) : nil,
            mirrorCopy: mirrorDeletion == .choose ? mirrorCopy.map { .value($0) } : nil)
        // The typed name is the person's acceptance of deleting now; anything else the daemon asks is put to them.
        let accepted: Set<String> = now ? ["vault_delete_now"] : []
        if await remove.run(payload, accepting: accepted) != nil {
            onDeleted()
            dismiss()
        } else {
            if remove.error?.code == MirrorActions.copyChoiceRequired {
                // The vault is mirrored after all: ask, then the person sends it again.
                mirrorChoiceRequired = true
                Task { await mirror?.refresh() }
            }
            if remove.error?.code == "several_remotes_unsupported" {
                // It got another bucket since the plan was read: the sheet then says what happens to them.
                Task { await self.plan.refresh() }
            }
            if now, remove.confirmation == nil { step = .choose }
        }
    }

    /// Only the vault's one bucket can be emptied with it: with several there is no choice.
    private func deletesUpstream(_ plan: WsModel.VaultRemovalPlan) -> Bool { deleteUpstream && plan.bucketNames.count <= 1 }

    private static func keyAtRisk(_ plan: WsModel.VaultRemovalPlan, deleteUpstream: Bool) -> Bool {
        plan.type == WsModel.VaultRemovalPlan.TypeValue.s3 && plan.encryptedUpstream && !deleteUpstream
            && !plan.keyExported
    }

    private static func `where`(_ plan: WsModel.VaultRemovalPlan) -> String {
        let bucket = plan.bucket ?? "the bucket"
        return plan.provider.map { "\(bucket) (\($0))" } ?? bucket
    }
}
