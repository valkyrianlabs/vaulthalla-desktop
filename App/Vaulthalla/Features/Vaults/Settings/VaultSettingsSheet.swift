import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Vault Settings (#131): the settings the node supports for one vault, from the vault's detail screen. General
/// (name, description, quota, names, active), Storage and Sync for S3 vaults (on a node that knows a vault's buckets one
/// by one, Storage is ``VaultBucketsTab``), Storage for a local vault its node can move to a bucket
/// (``VaultFirstBucketTab``), Server Space where the node can free its disk of files
/// (``ServerSpaceSettings``), and Recovery (mode, provider retention,
/// unfinished-upload cleanup, snapshots, local versioning, the cost alert). Each tab saves on its own with the
/// existing commands (`storage.vault.update`, `vault.recovery.update`) and sends only what changed. The node
/// authorizes and validates every change as the paired account; its questions (encryption waiver, shorter retention,
/// adopting the bucket) and the cost disclosure are put to the person in its words, and nothing is accepted for them.
/// A failed or declined save leaves the tab's form as the person left it and the saved values as they were.
struct VaultSettingsSheet: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general, storage, space, sync, trash, recovery
        var id: Self { self }

        var title: String {
            switch self {
            case .general: "General"
            case .storage: "Storage"
            case .space: "Server Space"
            case .sync: "Sync"
            case .trash: "Trash"
            case .recovery: "Recovery"
            }
        }
    }

    var vault: WsModel.Vault
    var node: Node
    var queries: NodeQueries
    /// Opened to give a local vault its first bucket.
    var addsBucket: Bool

    @State private var tab: Tab
    @State private var general: FormState<WsModel.Vault, VaultGeneralDraft>
    @State private var storage: FormState<WsModel.Vault, VaultStorageDraft>
    @State private var sync: FormState<WsModel.RemoteSyncPolicy, VaultSyncDraft>?
    @State private var recovery: FormState<WsModel.RecoveryStatus, VaultRecoveryDraft>?
    @State private var spaceLimit = ServerSpaceLimitDraft(limit: nil)
    @State private var confirmsDiscard = false
    /// Kept once known: a connection that drops takes no tab away.
    @State private var attachesBuckets: Bool
    /// Discarding goes on to the server's Recovery Keys.
    @State private var leavesForKeys = false

    @State private var generalUpdate: NodeMutation<Ws.Storage.Vault.Update>
    @State private var storageUpdate: NodeMutation<Ws.Storage.Vault.Update>
    @State private var syncUpdate: NodeMutation<Ws.Storage.Vault.Update>
    @State private var limitUpdate: NodeMutation<Ws.Storage.Vault.Update>
    @State private var recoveryUpdate: NodeMutation<Ws.Vault.Recovery.Update>
    @State private var suspend: NodeMutation<Ws.Vault.Recovery.Suspend>

    private let detail: NodeQuery<Ws.Storage.Vault.Get>
    private let status: NodeQuery<Ws.Vault.Recovery.Status>
    private let session: NodeQuery<Ws.Auth.IsAuthenticated>
    /// For an S3 vault only, like ``space``; a local one can become one while this is open.
    private let credentials: NodeQuery<Ws.Storage.ApiKey.List>
    /// nil on a node that can't free its disk of files.
    private let space: NodeQuery<Ws.Fs.Local.Status>?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    init(vault: WsModel.Vault, node: Node, queries: NodeQueries, tab: Tab = .general, addsBucket: Bool = false) {
        self.vault = vault
        self.addsBucket = addsBucket
        _attachesBuckets = State(initialValue: queries.attachesBuckets)
        self.node = node
        self.queries = queries
        _tab = State(initialValue: tab)
        _general = State(initialValue: FormState(vault, VaultGeneralDraft.init))
        _storage = State(initialValue: FormState(vault, VaultStorageDraft.init))
        _sync = State(initialValue: vault.sync.map { FormState($0, VaultSyncDraft.init) })
        detail = queries.query(Ws.Storage.Vault.Get.self, .init(id: vault.id))
        status = queries.query(Ws.Vault.Recovery.Status.self, .init(vaultID: vault.id))
        session = queries.query(Ws.Auth.IsAuthenticated.self)
        credentials = queries.query(Ws.Storage.ApiKey.List.self)
        space = queries.managesServerSpace ? queries.query(Ws.Fs.Local.Status.self, .init(vaultID: vault.id)) : nil
        let vaultReads = ["storage.vault", "stats.system.storage", "stats.vault"]
        let recoveryReads = ["vault.recovery", "recovery"]
        _generalUpdate = State(initialValue: NodeMutation(Ws.Storage.Vault.Update.self, on: queries, invalidating: vaultReads))
        _storageUpdate = State(initialValue: NodeMutation(Ws.Storage.Vault.Update.self, on: queries, invalidating: vaultReads))
        _syncUpdate = State(initialValue: NodeMutation(Ws.Storage.Vault.Update.self, on: queries,
                                                       invalidating: vaultReads + ["stats.vault.sync"]))
        _limitUpdate = State(initialValue: NodeMutation(Ws.Storage.Vault.Update.self, on: queries,
                                                        invalidating: vaultReads + ["fs.local"]))
        _recoveryUpdate = State(initialValue: NodeMutation(Ws.Vault.Recovery.Update.self, on: queries,
                                                           invalidating: recoveryReads))
        _suspend = State(initialValue: NodeMutation(Ws.Vault.Recovery.Suspend.self, on: queries,
                                                    invalidating: recoveryReads))
    }

    private var current: WsModel.Vault { detail.value?.vault ?? vault }
    private var isS3: Bool { current.type == WsModel.Vault.TypeValue.s3 }
    private var tabs: [Tab] {
        let offered: [Tab] = isS3 ? Tab.allCases.filter { $0 != .space || space != nil }
            : getsFirstBucket ? [.general, .storage, .trash, .recovery] : [.general, .trash, .recovery]
        return offered.filter { $0 != .trash || queries.supports(command: .trashKeepSet) != .no }
    }

    /// The vault is on the server only, and the node can move it to a bucket.
    private var getsFirstBucket: Bool {
        current.type == WsModel.Vault.TypeValue.local && attachesBuckets
    }

    /// The account this Mac acts for; nil until known (the node decides then).
    private var actor: AccessActor? { session.value?.user.map(AccessActor.init) }

    private var editAvailability: SettingAvailability {
        guard let actor else { return .available }
        return actor.canEditVaults
            ? .available : .unavailable("Your role can view these settings but not change them.")
    }

    private var showsBuckets: Bool { isS3 && queries.showsBuckets }
    private var several: Bool { showsBuckets && current.hasSeveralBuckets }

    private var bucketAvailability: SettingAvailability { .buckets(actor) }

    private var canConfigureUpstream: Bool { actor.map { $0.has("admin.upstream.configure") } ?? true }

    private var isDirty: Bool {
        general.isDirty || storage.isDirty || sync?.isDirty == true || recovery?.isDirty == true
            || spaceLimit.isChanged
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Picker("Section", selection: $tab) {
                ForEach(tabs) { Text($0 == .storage && several ? "Buckets" : $0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            Divider()

            Group {
                switch tab {
                case .general:
                    GeneralSettingsForm(state: $general, editable: editAvailability, update: generalUpdate)
                case .storage:
                    storageTab
                case .space:
                    spaceTab
                case .sync:
                    syncTab
                case .trash:
                    VaultTrashSettings(vaultID: vault.id, queries: queries, editable: editAvailability)
                case .recovery:
                    recoveryTab
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)

            Divider()
            HStack {
                Text(isDirty ? "Unsaved changes are kept per tab until you save or revert them." : "")
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                Spacer()
                Button("Done") { leave(forKeys: false) }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 640, height: 700)
        .environment(queries)
        .observing(detail)
        .observing(status)
        .observing(session)
        .onChange(of: queries.attachesBuckets) { _, does in if does { attachesBuckets = true } }
        .task(id: isS3) { if isS3 { await credentials.observe(polling: nil) } }
        // The figures move while a job runs, and with every sync.
        .task(id: isS3) { if isS3, let space { await space.observe(polling: .seconds(10)) } }
        .onChange(of: space?.value?.status.limitBytes, initial: true) { _, limit in
            if !spaceLimit.isChanged { spaceLimit = ServerSpaceLimitDraft(limit: limit) }
        }
        .onChange(of: detail.value?.vault, initial: true) { _, newer in
            guard let newer else { return }
            general.offer(newer)
            // With several buckets these settings are each bucket's own: an edit left here could not be saved.
            if queries.showsBuckets, newer.hasSeveralBuckets { storage.revert() }
            storage.offer(newer)
            if let policy = newer.sync {
                if sync == nil { sync = FormState(policy, VaultSyncDraft.init) } else { sync?.offer(policy) }
            }
        }
        .onChange(of: status.value?.status, initial: true) { _, newer in
            guard let newer else { return }
            if recovery == nil { recovery = FormState(newer, VaultRecoveryDraft.init) } else { recovery?.offer(newer) }
        }
        .serverConfirmation(generalUpdate, title: "Save the change?", confirmLabel: "Save")
        .serverConfirmation(storageUpdate, title: "Change how objects are stored?", confirmLabel: "Accept and Save")
        .serverConfirmation(limitUpdate, title: "Change the limit?", confirmLabel: "Change")
        .serverConfirmation(syncUpdate, title: "Save the sync policy?", confirmLabel: "Save")
        .confirmationDialog("Discard unsaved changes?", isPresented: $confirmsDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { close() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Saved settings stay as they are on \(node.displayName).")
        }
        .interactiveDismissDisabled(isDirty || generalUpdate.isRunning || storageUpdate.isRunning
                                    || limitUpdate.isRunning || syncUpdate.isRunning || recoveryUpdate.isRunning)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VaultGlyph(isS3: isS3, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Vault Settings")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.fg)
                Text("\(current.name) on \(node.displayName)")
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    /// The vault's credential's provider, for its storage classes.
    private var provider: String? {
        guard let id = current.apiKeyID else { return nil }
        return credentials.value?.keys.first { $0.apiKeyID == id }?.provider
    }

    /// Where a refusal about the vault's buckets can be put right.
    private func open(_ place: BucketRefusal.Place) {
        switch place {
        case .sync: tab = .sync
        case .recovery: tab = .recovery
        case .recoveryKeys: leave(forKeys: true)
        }
    }

    private func leave(forKeys: Bool) {
        leavesForKeys = forKeys
        if isDirty { confirmsDiscard = true } else { close() }
    }

    private func close() {
        dismiss()
        if leavesForKeys { model.selectNode(node.id, section: .recoveryKeys) }
    }

    @ViewBuilder
    private var storageTab: some View {
        if getsFirstBucket {
            VaultFirstBucketTab(vault: current, node: node, queries: queries, manage: bucketAvailability,
                                opensAdding: addsBucket, onOpen: open)
        } else if showsBuckets {
            VaultBucketsTab(vault: current, node: node, queries: queries, credentials: credentials.value?.keys ?? [],
                            manage: bucketAvailability, onOpen: open,
                            onServerSpace: space == nil ? nil : { tab = .space }) { sections in
                StorageSettingsForm(state: $storage, editable: editAvailability, update: storageUpdate,
                                    provider: provider, buckets: sections)
            }
        } else {
            StorageSettingsForm(state: $storage, editable: editAvailability, update: storageUpdate, provider: provider)
        }
    }

    @ViewBuilder
    private var spaceTab: some View {
        if let space {
            if let status = space.value?.status {
                ServerSpaceSettings(vault: current, queries: queries, status: status, editable: editAvailability,
                                    draft: $spaceLimit, update: limitUpdate)
            } else {
                SettingsMessage(query: space, subject: "what this vault has on the server", empty: nil)
            }
        }
    }

    @ViewBuilder
    private var syncTab: some View {
        if let binding = Binding($sync) {
            SyncSettingsForm(state: binding, several: several, oneRule: queries.hasHybridVaults,
                             readable: detail.value?.vault.storageLayout.map { $0 != "opaque_v1" } ?? true, update: syncUpdate)
        } else {
            SettingsMessage(query: detail, subject: "this vault's sync policy",
                            empty: "The node sent no sync policy for this vault.")
        }
    }

    @ViewBuilder
    private var recoveryTab: some View {
        if let binding = Binding($recovery) {
            RecoverySettingsForm(state: binding, vaultName: current.name, isS3: isS3, several: several,
                                 canConfigureUpstream: canConfigureUpstream, queries: queries,
                                 update: recoveryUpdate, suspend: suspend)
        } else {
            SettingsMessage(query: status, subject: "this vault's recovery settings", empty: nil)
        }
    }
}

// MARK: - Form state

/// A form's draft and the saved value it was made from. Patches compare against that saved value, so a setting the
/// person didn't touch is never sent, even when someone else changed it meanwhile.
struct FormState<Saved: Equatable, Draft: Equatable> {
    private(set) var saved: Saved
    var draft: Draft
    private let make: (Saved) -> Draft

    init(_ saved: Saved, _ make: @escaping (Saved) -> Draft) {
        self.saved = saved
        self.make = make
        draft = make(saved)
    }

    var isDirty: Bool { draft != make(saved) }

    /// A newer saved value (a refresh): taken only while nothing is edited.
    mutating func offer(_ newer: Saved) {
        guard newer != saved, !isDirty else { return }
        saved = newer
        draft = make(newer)
    }

    /// What the node answered a save with.
    mutating func accept(_ newer: Saved) {
        saved = newer
        draft = make(newer)
    }

    mutating func revert() { draft = make(saved) }
}

// MARK: - Shared parts

/// A tab's grouped form with its own error and Revert / Save bar.
struct SettingsFormPage<Content: View>: View {
    var error: WsError?
    var isDirty: Bool
    var isRunning: Bool
    var canSave: Bool
    var saveTitle = "Save"
    var onRevert: () -> Void
    var onSave: () async -> Void
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form { content }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .disabled(isRunning)

            MutationError(error: error)
                .padding(.horizontal, 20)

            HStack(spacing: 8) {
                if isRunning {
                    ProgressView().controlSize(.small)
                    Text("Saving…").font(.callout).foregroundStyle(.fgSubtle)
                }
                Spacer()
                Button("Revert", action: onRevert)
                    .disabled(!isDirty || isRunning)
                Button(saveTitle) { Task { await onSave() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave || isRunning)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

/// A footer line: a problem in red, else a reason the setting is unavailable, else the explanation.
struct SettingFooter: View {
    var problem: String?
    var unavailable: String?
    var text: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let problem {
                Text(problem).foregroundStyle(StatusTone.danger.color)
            }
            if let unavailable {
                Label(unavailable, systemImage: "lock")
                    .foregroundStyle(StatusTone.warn.color)
            }
            if let text {
                Text(text).foregroundStyle(.fgSubtle)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A tab whose read hasn't arrived: loading, its failure, or `empty`.
private struct SettingsMessage<R: WsRequest>: View {
    var query: NodeQuery<R>
    var subject: String
    var empty: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch query.state {
            case .idle, .loading:
                ProgressView("Loading \(subject)…").controlSize(.small)
            case .failed(let error):
                if case .denied = QueryProblem(error) {
                    Callout(tone: .info, systemImage: "lock") {
                        Text("Your role can't view \(subject).")
                    }
                } else {
                    InlineProblem(error: error, subject: subject)
                }
            case .loaded:
                if let empty {
                    Text(empty).font(.callout).foregroundStyle(.fgSubtle)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - General

private struct GeneralSettingsForm: View {
    @Binding var state: FormState<WsModel.Vault, VaultGeneralDraft>
    var editable: SettingAvailability
    var update: NodeMutation<Ws.Storage.Vault.Update>

    var body: some View {
        let draft = state.draft
        SettingsFormPage(error: update.error, isDirty: state.isDirty, isRunning: update.isRunning,
                         canSave: editable.isAvailable && state.isDirty && draft.problem == nil,
                         onRevert: { state.revert(); update.reset() }, onSave: save) {
            if let reason = editable.reason {
                Section {
                    Callout(tone: .info, systemImage: "lock") { Text(reason) }
                }
            }
            Group {
                Section {
                    TextField("Name", text: $state.draft.name)
                    TextField("Description", text: $state.draft.summary, axis: .vertical)
                        .lineLimit(2...4)
                    LabeledContent("Quota") {
                        HStack(spacing: 6) {
                            TextField("Quota", text: $state.draft.quotaAmount, prompt: Text("Unlimited"))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 140)
                            Picker("Unit", selection: $state.draft.quotaUnit) {
                                ForEach(ByteUnit.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                } header: {
                    Text("Details")
                } footer: {
                    SettingFooter(problem: draft.nameProblem ?? draft.quotaProblem,
                                  text: "The name shows in Files, shares and the web console. An empty quota means none.")
                }

                Section {
                    TextField("Slug", text: $state.draft.slug)
                        .autocorrectionDisabled()
                    TextField("FUSE folder name", text: $state.draft.fuseName, prompt: Text(draft.slug))
                        .autocorrectionDisabled()
                } header: {
                    Text("Names on disk and over S3")
                } footer: {
                    SettingFooter(problem: draft.slugProblem ?? draft.fuseProblem,
                                  text: "The slug names the vault in the S3 gateway and default folders. The FUSE folder is the vault's folder under the node's mount, now “\(state.saved.effectiveFuseName)”; empty means the slug.")
                }

                Section {
                    Toggle("Active", isOn: $state.draft.isActive)
                } footer: {
                    SettingFooter(text: draft.isActive ? "The vault is mounted and usable."
                                  : "An inactive vault is not mounted and refuses file access.")
                }
            }
            .disabled(!editable.isAvailable)
        }
    }

    private func save() async {
        guard let payload = state.draft.payload(saved: state.saved) else { return }
        if let response = await update.run(payload) { state.accept(response.vault) }
    }
}

// MARK: - Storage

private struct StorageSettingsForm: View {
    @Binding var state: FormState<WsModel.Vault, VaultStorageDraft>
    var editable: SettingAvailability
    var update: NodeMutation<Ws.Storage.Vault.Update>
    var provider: String?
    /// The vault's one bucket, on a node that knows buckets one by one, in place of its name and credential.
    var buckets: VaultBucketSections?

    var body: some View {
        let saved = state.saved
        let tiers = tiers
        SettingsFormPage(error: update.error, isDirty: state.isDirty, isRunning: update.isRunning,
                         canSave: editable.isAvailable && state.isDirty,
                         onRevert: { state.revert(); update.reset() }, onSave: save) {
            // The buckets' own reason covers this one.
            if let reason = editable.reason, buckets == nil {
                Section {
                    Callout(tone: .info, systemImage: "lock") { Text(reason) }
                }
            }
            if let buckets { buckets } else { location(saved) }

            Section {
                if let tiers {
                    Picker("Storage tier", selection: $state.draft.storageTier) {
                        ForEach(tiers, id: \.id) { Text($0.title).tag($0.id) }
                        if !tiers.contains(where: { $0.id == state.draft.storageTier }) {
                            Text(state.draft.storageTier).tag(state.draft.storageTier)
                        }
                    }
                } else {
                    TextField("Storage tier", text: $state.draft.storageTier, prompt: Text("Provider default"))
                        .autocorrectionDisabled()
                }
                Toggle("Encrypt objects before upload", isOn: $state.draft.encryptUpstream)
            } header: {
                Text("Storage options")
            } footer: {
                SettingFooter(text: "\(tierHint)\(encryptionText) Turning encryption on or off over a bucket that already holds objects asks you to accept a waiver first.")
            }
            .disabled(!editable.isAvailable)
        }
    }

    /// A node that knows buckets one by one takes every tier its provider has; an older one keeps the shorter list.
    private var tiers: [(id: String, title: String)]? {
        buckets == nil ? VaultStorageDraft.tiers(provider: provider)
            : BucketTier.choices(provider: provider)?.map { ($0.id, $0.title) }
    }

    private var tierHint: String {
        guard buckets != nil, let hint = BucketTier.hint(state.draft.storageTier, provider: provider) else { return "" }
        return hint + " "
    }

    private func location(_ saved: WsModel.Vault) -> some View {
        Section {
            LabeledContent("Bucket", value: saved.bucket ?? "not available")
            LabeledContent("Credential", value: saved.apiKeyID.map { "#\($0)\(provider.map { " · \($0)" } ?? "")" }
                ?? "not available")
        } header: {
            Text("Where objects live")
        } footer: {
            SettingFooter(text: "Pointing the vault at another bucket or credential, or moving it to and from local storage, is done in the web console or CLI: existing objects don't move with it.")
        }
    }

    /// The console's encryption wording (`encryptionCopy.ts`): opaque-layout vaults hide names too.
    private var encryptionText: String {
        guard state.draft.encryptUpstream else {
            return "Objects are stored in the bucket as plain files, readable by anyone with access to it."
        }
        return state.saved.storageLayout == "opaque_v1" && state.saved.encryptUpstream == true
            ? "Your storage provider only ever sees encrypted, opaquely named objects. It can't see your file names, folders or contents."
            : "File contents are encrypted before upload. File and folder names are visible to your storage provider."
    }

    private func save() async {
        guard let payload = state.draft.payload(saved: state.saved) else { return }
        if let response = await update.run(payload) { state.accept(response.vault) }
    }
}

// MARK: - Sync

private struct SyncSettingsForm: View {
    @Binding var state: FormState<WsModel.RemoteSyncPolicy, VaultSyncDraft>
    /// The vault is in several buckets: the policy applies to each, and none of them may win over the vault in a mirror.
    var several: Bool
    /// The node has hybrid vaults and the one rule for a vault and its bucket (server 1.44).
    var oneRule: Bool
    /// The bucket holds the files under their own names.
    var readable: Bool
    var update: NodeMutation<Ws.Storage.Vault.Update>

    /// Only a bucket with readable names can be changed by hand. Older servers want a setting of every vault.
    private var hasConflictSetting: Bool { !oneRule || readable }

    typealias Strategy = NewVaultDraft.Strategy
    typealias Conflict = NewVaultDraft.Conflict

    var body: some View {
        let draft = state.draft
        SettingsFormPage(error: update.error, isDirty: state.isDirty, isRunning: update.isRunning,
                         canSave: state.isDirty && draft.indexAgeProblem == nil && mirrorProblem(draft) == nil,
                         onRevert: { state.revert(); update.reset() }, onSave: save) {
            Section {
                Toggle("Scheduled sync", isOn: $state.draft.enabled)
                Picker("Strategy", selection: $state.draft.strategy) {
                    let choices = NewVaultDraft.strategies(hybrid: state.saved.strategy == Strategy.hybrid.rawValue, oneRule: oneRule)
                    ForEach(choices, id: \.self) { Text(NewVaultDraft.strategyTitle($0)).tag($0.rawValue) }
                    if !choices.map(\.rawValue).contains(draft.strategy) { Text(Format.words(draft.strategy)).tag(draft.strategy) }
                }
                if hasConflictSetting {
                    Picker("On conflict", selection: $state.draft.conflict) {
                        let choices = NewVaultDraft.s3Conflicts(oneRule: oneRule)
                        ForEach(choices, id: \.self) { Text(NewVaultDraft.conflictTitle($0)).tag($0.rawValue) }
                        if !choices.map(\.rawValue).contains(draft.conflict) {
                            Text(Format.words(draft.conflict)).tag(draft.conflict)
                        }
                    }
                }
                Picker("Interval", selection: $state.draft.intervalSeconds) {
                    ForEach(NewVaultDraft.intervals, id: \.seconds) { Text($0.title).tag($0.seconds) }
                    if !NewVaultDraft.intervals.contains(where: { $0.seconds == draft.intervalSeconds }) {
                        Text("Every \(Format.duration(seconds: draft.intervalSeconds))").tag(draft.intervalSeconds)
                    }
                }
                TextField("Max remote index age (seconds)", text: $state.draft.maxIndexAge, prompt: Text("No limit"))
                    .multilineTextAlignment(.trailing)
            } header: {
                Text("Sync policy")
            } footer: {
                SettingFooter(problem: mirrorProblem(draft) ?? draft.indexAgeProblem, text: hint(draft))
            }

            Section {
                Picker("Request guardrails", selection: $state.draft.guardrails) {
                    ForEach(VaultSyncDraft.Guardrails.allCases) { preset in
                        if preset != .custom || VaultSyncDraft.preset(state.saved.s3RequestBudget) == .custom {
                            Text(title(preset)).tag(preset)
                        }
                    }
                }
            } header: {
                Text("Request guardrails")
            } footer: {
                SettingFooter(text: guardrailHint(draft.guardrails))
            }
        }
    }

    /// Also when the node refused it, because the vault got another bucket since this was read.
    private func mirrorProblem(_ draft: VaultSyncDraft) -> String? {
        guard !oneRule, several || update.error?.code == "several_remotes_unsupported",
              MirrorPolicyRule.isRefused(strategy: draft.strategy, conflict: draft.conflict) else { return nil }
        return MirrorPolicyRule.text
    }

    private func hint(_ draft: VaultSyncDraft) -> String {
        var words: [String] = several ? ["Applies to each of the vault's buckets."] : []
        if let strategy = Strategy(rawValue: draft.strategy) { words.append(NewVaultDraft.strategyHint(strategy)) }
        if hasConflictSetting, let conflict = Conflict(rawValue: draft.conflict) { words.append(NewVaultDraft.conflictHint(conflict)) }
        if !draft.enabled { words.append("When off, the vault only syncs when someone starts a sync.") }
        words.append("The node checks your vault role's sync settings permission.")
        return words.joined(separator: " ")
    }

    private func title(_ preset: VaultSyncDraft.Guardrails) -> String {
        switch preset {
        case .custom: "Custom (keep the current limits)"
        default: NewVaultDraft.presetTitle(NewVaultDraft.GuardrailPreset(rawValue: preset.rawValue) ?? .balanced)
        }
    }

    private func guardrailHint(_ preset: VaultSyncDraft.Guardrails) -> String {
        switch preset {
        case .custom: "Per-run limits set elsewhere. They stay as they are unless you pick a preset; set each limit in the web console."
        default: NewVaultDraft.presetHint(NewVaultDraft.GuardrailPreset(rawValue: preset.rawValue) ?? .balanced)
        }
    }

    private func save() async {
        guard let patch = state.draft.patch(saved: state.saved) else { return }
        if let response = await update.run(.init(id: state.saved.vaultID, sync: patch)),
           let policy = response.vault.sync {
            state.accept(policy)
        }
    }
}
