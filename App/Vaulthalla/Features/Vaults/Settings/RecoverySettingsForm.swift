import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Vault Settings › Recovery: everything `vault.recovery.status` says, changed through `vault.recovery.update` (the
/// console's RecoveryPanel). Turning provider versioning on goes through the cost disclosure first. The daemon's
/// questions (a shorter retention, adopting the bucket) are shown in its words and resent only when the person
/// accepts; a disclosure the daemon asks for again opens the disclosure instead of a plain yes.
struct RecoverySettingsForm: View {
    @Binding var state: FormState<WsModel.RecoveryStatus, VaultRecoveryDraft>
    var vaultName: String
    var isS3: Bool
    /// The vault is in several buckets, where the provider can't keep its earlier versions.
    var several = false
    var canConfigureUpstream: Bool
    var queries: NodeQueries
    var update: NodeMutation<Ws.Vault.Recovery.Update>
    var suspend: NodeMutation<Ws.Vault.Recovery.Suspend>

    /// The retention whose cost disclosure is open.
    @State private var disclosing: String?

    typealias Mode = WsModel.RecoveryStatus.Mode

    private var saved: WsModel.RecoveryStatus { state.saved }
    private var draft: VaultRecoveryDraft { state.draft }

    private var cleanup: MultipartCleanupState {
        MultipartCleanupState(saved, isS3: isS3, canConfigureUpstream: canConfigureUpstream)
    }

    /// Whether provider versioning can be chosen or its retention changed here.
    private var providerAvailability: SettingAvailability {
        if several {
            return .unavailable("Works with one bucket only, and this vault has several. Use local snapshots.")
        }
        let provider = saved.provider
        if !provider.supported {
            return .unavailable(provider.unsupportedReason.isEmpty
                ? "This provider doesn't support versioning." : provider.unsupportedReason)
        }
        return canConfigureUpstream ? .available : .unavailable("Needs the admin.upstream.configure permission.")
    }

    private var entering: Bool { draft.entersProviderVersioning(saved: saved) }

    private var payload: VaultRecoveryDraft.Payload? {
        draft.payload(saved: saved, multipartEditable: cleanup.isEditable)
    }

    var body: some View {
        SettingsFormPage(error: update.error ?? suspend.error, isDirty: state.isDirty,
                         isRunning: update.isRunning || suspend.isRunning,
                         canSave: payload != nil && draft.problem == nil,
                         saveTitle: entering ? "Review Costs and Enable…" : "Save",
                         onRevert: { state.revert(); update.reset(); suspend.reset() }, onSave: save) {
            if !saved.warnings.isEmpty {
                Section {
                    Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                        ForEach(saved.warnings, id: \.self) { Text($0) }
                    }
                }
            }
            modeSection
            if !several { providerSection }
            snapshotSection
            localVersioningSection
            if isS3, !several { alertSection }
        }
        .sheet(item: Binding(get: { disclosing.map(DisclosureRequest.init) }, set: { disclosing = $0?.retention })) { request in
            RecoveryDisclosureSheet(vaultID: saved.vaultID, vaultName: vaultName, retention: request.retention,
                                    queries: queries, base: payload ?? .init(vaultID: saved.vaultID)) { status in
                state.accept(status)
            }
        }
        .confirmationDialog(confirmationTitle, isPresented: asking, titleVisibility: .visible,
                            presenting: update.confirmation) { request in
            if request.isAcceptable {
                Button(confirmationLabel(request.code), role: request.code == RecoveryConfirmation.retentionShorten
                       ? .destructive : nil) {
                    Task { if let response = await update.confirm(request) { state.accept(response.status) } }
                }
            }
            Button(request.isAcceptable ? "Cancel" : "OK", role: .cancel) {}
        } message: { request in
            Text(request.isAcceptable ? confirmationMessage(request) : "\(request.message)\n\n\(request.confirmation?.summary ?? "")")
        }
        .confirmationDialog("Suspend versioning on this bucket?", isPresented: suspending, titleVisibility: .visible,
                            presenting: suspend.confirmation) { request in
            Button("Suspend Versioning", role: .destructive) {
                Task { if let response = await suspend.confirm(request) { state.accept(response.status) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
        .onChange(of: update.confirmation?.id) { _, _ in
            // The disclosure (and unpriced costs) are answered by the disclosure, never by a plain yes.
            guard let request = update.confirmation, RecoveryConfirmation.answeredByDisclosure.contains(request.code)
            else { return }
            update.confirmation = nil
            disclosing = draft.retention.isEmpty ? VaultRecoveryDraft.retention(saved.provider) : draft.retention
        }
    }

    // MARK: Mode and retention

    private var modeSection: some View {
        Section {
            modeRow(Mode.off, "Off", "No new snapshots. Existing snapshots and versions stay recoverable.", nil)
            modeRow(Mode.localSnapshots, "Local snapshots",
                    "People can create named snapshots of files and folders, stored encrypted on this server and counted against the vault quota.",
                    nil)
            if isS3 {
                modeRow(Mode.providerVersioning, "Provider versioning",
                        "The bucket keeps every version of every object. The provider bills for the versions it keeps.",
                        providerAvailability.reason)
            }
            if draft.mode == Mode.providerVersioning {
                Picker("Keep replaced versions for", selection: $state.draft.retention) {
                    if draft.retention.isEmpty { Text("Choose…").tag("") }
                    ForEach(VaultRecoveryDraft.retentionChoices(current: VaultRecoveryDraft.retention(saved.provider)),
                            id: \.value) { Text($0.title).tag($0.value) }
                }
                .disabled(!providerAvailability.isAvailable)
            }
        } header: {
            Text("Mode")
        } footer: {
            SettingFooter(problem: draft.retentionProblem,
                          unavailable: draft.mode == Mode.providerVersioning ? providerAvailability.reason : nil,
                          text: modeFooter)
        }
    }

    private var modeFooter: String? {
        if draft.mode == Mode.providerVersioning {
            return entering
                ? "Older versions are permanently deleted by the provider after this period. Choose one; there is no default. You'll see the estimated cost before anything changes."
                : "Older versions are permanently deleted by the provider after this period. A shorter period asks you to confirm first."
        }
        if saved.mode == Mode.providerVersioning, saved.provider.status == "enabled" {
            return "This changes Vaulthalla's preference only. The bucket stays versioned and keeps the versions it has; use Suspend Versioning to stop new versions."
        }
        return nil
    }

    private func modeRow(_ mode: String, _ title: String, _ hint: String, _ unavailable: String?) -> some View {
        let selected = draft.mode == mode
        return Button {
            state.draft.mode = mode
            if mode == Mode.providerVersioning, draft.retention.isEmpty {
                state.draft.retention = VaultRecoveryDraft.retention(saved.provider)
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentText : Color.fgSubtle)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title).foregroundStyle(.fg)
                        if saved.mode == mode {
                            Text("Current")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .foregroundStyle(.accentText)
                                .background(.accentSoft, in: Capsule())
                        }
                    }
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                    if let unavailable {
                        Text(unavailable)
                            .font(.caption)
                            .foregroundStyle(StatusTone.warn.color)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(unavailable != nil && saved.mode != mode)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Provider versioning

    @ViewBuilder
    private var providerSection: some View {
        let provider = saved.provider
        if isS3 {
            Section {
                LabeledContent("Versioning", value: Format.words(provider.status))
                LabeledContent("Bucket management", value: Format.words(provider.bucketState))
                LabeledContent("Retention", value: retentionText(provider))
                LabeledContent("Replaced versions expire",
                               value: provider.effectiveNoncurrentDays.map { "After \($0) days" } ?? "Never (kept until deleted)")
                cleanupRows
                if provider.status == "enabled", canConfigureUpstream {
                    HStack {
                        Spacer()
                        Button("Suspend Versioning…", role: .destructive) { Task { await suspendVersioning() } }
                            .disabled(suspend.isRunning || update.isRunning)
                    }
                }
            } header: {
                Text("Provider versioning")
            } footer: {
                SettingFooter(problem: draft.multipartProblem, unavailable: cleanup.availability.reason,
                              text: cleanupText + (provider.warnings.isEmpty ? "" : "\n\n" + provider.warnings.joined(separator: "\n")))
            }
        } else {
            Section {
                LabeledContent("Cancel unfinished uploads", value: "Not available")
            } header: {
                Text("Provider versioning")
            } footer: {
                SettingFooter(text: "Provider versioning and unfinished-upload cleanup apply to S3, R2 and Backblaze B2 vaults. This vault keeps its files on the node.")
            }
        }
    }

    @ViewBuilder
    private var cleanupRows: some View {
        switch cleanup {
        case .editable:
            Picker("Cancel unfinished uploads", selection: $state.draft.multipartOn) {
                Text("After").tag(true)
                Text("Off").tag(false)
            }
            .pickerStyle(.segmented)
            if draft.multipartOn {
                LabeledContent("After") {
                    HStack(spacing: 6) {
                        TextField("Days", text: $state.draft.multipartDays)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 60)
                        Stepper("Days", value: cleanupDays, in: 1...MultipartCleanupState.maxDays)
                            .labelsHidden()
                        Text("days").foregroundStyle(.fgSubtle)
                    }
                }
            }
        case .readOnly(let days, _):
            LabeledContent("Cancel unfinished uploads", value: days > 0 ? "After \(days) days" : "Off")
        case .olderNode, .notApplicable:
            LabeledContent("Cancel unfinished uploads", value: "Not available")
        }
        if let onBucket = MultipartCleanupBucketState(saved) {
            cleanupBucketLine(onBucket)
        }
    }

    /// Whether the saved setting is on the bucket's lifecycle rule (the node's last confirmation), and if not, why.
    private func cleanupBucketLine(_ onBucket: MultipartCleanupBucketState) -> some View {
        let applied = onBucket == .applied
        return Label {
            Text(onBucket.text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: applied ? "checkmark.circle" : "clock")
        }
        .font(.caption)
        .foregroundStyle(applied ? Color.fgSubtle : StatusTone.warn.color)
    }

    private var cleanupDays: Binding<Int64> {
        Binding(get: { Int64(draft.multipartDays.trimmingCharacters(in: .whitespaces)) ?? MultipartCleanupState.defaultDays },
                set: { state.draft.multipartDays = String($0) })
    }

    private var cleanupText: String {
        "The provider discards the parts of uploads left unfinished for this many days (Vaulthalla starts with 7). Off keeps those parts in the bucket, billed as storage, until someone deletes them."
    }

    private func retentionText(_ provider: WsModel.RecoveryProviderVersioningState) -> String {
        switch provider.retentionMode {
        case "indefinite": "Indefinitely"
        case "days": provider.retentionDays.map { "\($0) days" } ?? "Not set"
        case "latest": "Only the latest version"
        default: "Not set"
        }
    }

    // MARK: Snapshots, local versioning, alert

    private var snapshotSection: some View {
        Section {
            LabeledContent("Stored", value: "\(saved.snapshots.count.formatted()) snapshot\(saved.snapshots.count == 1 ? "" : "s") · \(Format.bytes(saved.snapshots.storedBytes))")
            gibField("Snapshot quota", text: $state.draft.snapshotQuota, prompt: "No snapshot quota")
        } header: {
            Text("Snapshots")
        } footer: {
            SettingFooter(problem: draft.snapshotQuotaProblem, text: "Empty: no snapshot quota (the vault quota still applies).")
        }
    }

    private var localVersioningSection: some View {
        Section {
            Toggle("Keep earlier versions of files on this server", isOn: $state.draft.localEnabled)
            TextField("Keep the newest (per file)", text: $state.draft.keepLast, prompt: Text("No limit"))
                .multilineTextAlignment(.trailing)
            TextField("Maximum age (days)", text: $state.draft.maxAgeDays, prompt: Text("No limit"))
                .multilineTextAlignment(.trailing)
            gibField("Quota", text: $state.draft.localQuota, prompt: "No limit")
            LabeledContent("Kept", value: "\(saved.versions.count.formatted()) version\(saved.versions.count == 1 ? "" : "s") · \(Format.bytes(saved.versions.storedBytes))")
        } header: {
            Text("Local versioning")
        } footer: {
            SettingFooter(problem: draft.keepLastProblem ?? draft.maxAgeProblem ?? draft.localQuotaProblem,
                          text: "Each time a file's contents change, the previous encrypted contents are kept; renames don't create versions. The oldest go first past a limit, and a tighter limit asks you to confirm first.")
        }
    }

    private var alertSection: some View {
        Section {
            TextField("Monthly threshold (\(saved.costAlertMonthly?.currency ?? "catalog currency"))",
                      text: $state.draft.costAlert, prompt: Text("Not set"))
                .multilineTextAlignment(.trailing)
        } header: {
            Text("Versioning cost alert")
        } footer: {
            SettingFooter(problem: draft.costAlertProblem,
                          text: "Notifies operators when the estimated monthly versioning cost goes over this amount. Alerts never block writes or turn versioning off. Empty clears it.")
        }
    }

    private func gibField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: text, prompt: Text(prompt))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 160)
                Text("GiB").foregroundStyle(.fgSubtle)
            }
        }
    }

    // MARK: Actions

    private func save() async {
        guard let payload else { return }
        if entering {
            disclosing = draft.retention
            return
        }
        suspend.reset()
        if let response = await update.run(payload) { state.accept(response.status) }
    }

    private func suspendVersioning() async {
        update.reset()
        // The daemon asks first (`recovery_versioning_suspend`); its question is shown before anything changes.
        if let response = await suspend.run(.init(vaultID: saved.vaultID)) { state.accept(response.status) }
    }

    // MARK: The daemon's questions

    private var asking: Binding<Bool> {
        Binding(get: {
            update.confirmation.map { !RecoveryConfirmation.answeredByDisclosure.contains($0.code) } ?? false
        }, set: { if !$0 { update.confirmation = nil } })
    }

    private var suspending: Binding<Bool> {
        Binding(get: { suspend.confirmation != nil }, set: { if !$0 { suspend.confirmation = nil } })
    }

    private var confirmationTitle: String {
        switch update.confirmation?.code {
        case RecoveryConfirmation.retentionShorten: "Shorten version retention?"
        case RecoveryConfirmation.adoption: "Let Vaulthalla manage this bucket?"
        default: "Save the change?"
        }
    }

    private func confirmationLabel(_ code: String) -> String {
        switch code {
        case RecoveryConfirmation.retentionShorten: "Shorten Retention"
        case RecoveryConfirmation.adoption: "Adopt the Bucket"
        default: "Save"
        }
    }

    private func confirmationMessage(_ request: ConfirmationRequest<Ws.Vault.Recovery.Update>) -> String {
        switch request.code {
        case RecoveryConfirmation.retentionShorten:
            "\(request.message) Deleted versions can't be recovered afterwards."
        case RecoveryConfirmation.adoption:
            "\(request.message) Vaulthalla then manages the bucket's versioning and its own lifecycle rule; rules other applications added are kept as they are."
        default:
            request.message
        }
    }
}

/// The retention a disclosure sheet is open for.
private struct DisclosureRequest: Identifiable {
    var retention: String
    var id: String { retention }
}
