import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Vault Settings › Buckets, on a node that knows a vault's buckets one by one (`vault.remote.list`): what each holds,
/// its access and last sync, and adding, changing, syncing and removing one. A vault with one bucket keeps its storage
/// options below it; with several those are each bucket's own. Reading costs no request to any provider.
struct VaultBucketsTab<StorageOptions: View>: View {
    var vault: WsModel.Vault
    var node: Node
    var queries: NodeQueries
    var credentials: [WsModel.APIKey]
    var manage: SettingAvailability
    var onOpen: (BucketRefusal.Place) -> Void
    /// Opens Server Space; nil on a node without it.
    var onServerSpace: (() -> Void)?
    /// The one bucket's storage options in their own form page, given the sections above them.
    @ViewBuilder var single: (VaultBucketSections) -> StorageOptions

    @State private var sheet: VaultBucketSheet?

    var body: some View {
        let list = queries.query(Ws.Vault.Remote.List.self, .init(vaultID: vault.id))
        let status = queries.query(Ws.Vault.Remote.Status.self, .init(vaultID: .value(vault.id)))
        let buckets = list.value?.remotes ?? vault.remotes ?? []
        let answer = status.value?.vaults.first
        let operation = BucketOperation(answer)
        let isRunning = operation?.isWorking ?? false
        let sections = VaultBucketSections(
            vault: vault, node: node, queries: queries, buckets: buckets, isLoading: list.value == nil,
            error: list.error ?? list.refreshError, credentials: credentials, operation: operation,
            outcome: BucketRemovalOutcome(answer), attached: BucketAttachOutcome(answer), manage: manage, onOpen: onOpen,
            onServerSpace: onServerSpace, present: { sheet = $0 })

        VStack(spacing: 0) {
            if buckets.count > 1 {
                Form { sections }
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
            } else {
                single(sections)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .task(id: buckets.contains { $0.bucketState.isMoving }) {
            await list.observe(polling: buckets.contains { $0.bucketState.isMoving } ? .seconds(5) : .seconds(30))
        }
        .task(id: isRunning) { await status.observe(polling: isRunning ? .seconds(3) : nil) }
        // A bucket finished filling or went away, or a removal ended: the vault itself changed.
        .onChange(of: buckets.map { "\($0.id):\($0.state)" }) { old, _ in
            if !old.isEmpty { queries.invalidate(prefix: "storage.vault") }
        }
        .onChange(of: isRunning) { _, running in
            if !running { queries.refreshBuckets() }
        }
        .sheet(item: $sheet) { sheet in
            Group {
                switch sheet {
                case .add:
                    AddBucketSheet(vault: vault, buckets: buckets, node: node, queries: queries, onOpen: onOpen)
                case .settings(let bucket):
                    BucketSettingsSheet(vault: vault, bucket: bucket, node: node, queries: queries,
                                        provider: Self.provider(bucket, credentials), onOpen: onOpen)
                case .remove(let bucket, let choices):
                    RemoveBucketSheet(vault: vault, bucket: bucket, node: node, queries: queries, choices: choices,
                                      onOpen: onOpen)
                case .keep(let operation):
                    EndBucketOperationSheet(vault: vault, operation: operation, node: node, queries: queries,
                                            onOpen: onOpen)
                }
            }
            .environment(queries)
        }
        #if DEBUG
        .task { await openDebugSheet(list, status) }
        #endif
    }

    static func provider(_ bucket: VaultBucket, _ credentials: [WsModel.APIKey]) -> String? {
        bucket.providerName ?? credentials.first { $0.apiKeyID == bucket.apiKeyID }?.provider
    }

    #if DEBUG
    /// `-VHDebugBucketSheet add|settings|remove|keep` opens that sheet, for the last bucket (DebugSnapshot).
    private func openDebugSheet(_ list: NodeQuery<Ws.Vault.Remote.List>,
                                _ status: NodeQuery<Ws.Vault.Remote.Status>) async {
        guard let wanted = UserDefaults.standard.string(forKey: "VHDebugBucketSheet") else { return }
        while list.value == nil || status.value == nil, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let bucket = list.value?.remotes.last else { return }
        sheet = switch wanted {
        case "add": .add
        case "settings": .settings(bucket)
        case "remove": .remove(bucket, .init())
        case "keep": BucketOperation(status.value?.vaults.first).map { .keep($0) }
        default: nil
        }
    }
    #endif
}

/// What the Buckets tab opens above itself.
enum VaultBucketSheet: Identifiable {
    case add
    case settings(VaultBucket)
    case remove(VaultBucket, BucketRemovalChoices)
    case keep(BucketOperation)

    var id: String {
        switch self {
        case .add: "add"
        case .settings(let bucket): "settings-\(bucket.id)"
        case .remove(let bucket, _): "remove-\(bucket.id)"
        case .keep: "keep"
        }
    }
}

/// The Buckets tab's form sections: what runs, each bucket, adding one.
struct VaultBucketSections: View {
    var vault: WsModel.Vault
    var node: Node
    var queries: NodeQueries
    var buckets: [VaultBucket]
    var isLoading: Bool
    var error: WsError?
    var credentials: [WsModel.APIKey]
    var operation: BucketOperation?
    var outcome: BucketRemovalOutcome?
    /// Set for a while after the vault moved to its first bucket.
    var attached: BucketAttachOutcome?
    var manage: SettingAvailability
    var onOpen: (BucketRefusal.Place) -> Void
    var onServerSpace: (() -> Void)?
    var present: (VaultBucketSheet) -> Void

    private var several: Bool { buckets.count > 1 }

    var body: some View {
        if let reason = manage.reason {
            Section {
                Callout(tone: .info, systemImage: "lock") { Text(reason) }
            }
        }
        if let operation {
            BucketOperationSection(operation: operation, canManage: manage.isAvailable,
                                   onEnd: { present(.keep(operation)) }, onResume: resume)
        } else if let outcome {
            Section { BucketOutcomeLine(outcome: outcome) }
        }
        if case .moved? = attached {
            Section {
                AttachedVaultNote(vault: vault, tier: buckets.first?.storageTier, onServerSpace: onServerSpace)
            }
        }

        if buckets.isEmpty {
            Section {
                if let error {
                    InlineProblem(error: error, subject: "this vault's buckets")
                } else if isLoading {
                    ProgressView("Loading this vault's buckets…").controlSize(.small)
                } else {
                    Text("\(node.displayName) names no bucket for this vault.").foregroundStyle(.fgSubtle)
                }
            }
        } else if let error {
            Section { InlineProblem(error: error, subject: "this vault's buckets") }
        }
        ForEach(buckets, id: \.id) { bucket in
            BucketSection(vault: vault, bucket: bucket, several: several, isLocked: operation != nil,
                          credential: credentials.first { $0.apiKeyID == bucket.apiKeyID },
                          canManage: manage.isAvailable, node: node, queries: queries, onOpen: onOpen, present: present)
        }

        if !buckets.isEmpty {
            Section {
                if manage.isAvailable, operation == nil, buckets.count < BucketText.maxBuckets {
                    LabeledContent(several ? "Another full copy of this vault" : "A second full copy of this vault") {
                        Button("Add a Bucket…") { present(.add) }
                    }
                }
            } footer: {
                SettingFooter(text: footer)
            }
        }
    }

    private var footer: String {
        if buckets.count >= BucketText.maxBuckets { return "A vault can be in \(BucketText.maxBuckets) buckets at most." }
        return several
            ? "Each bucket gets a full copy of this vault, encrypted. If one is lost, the vault goes on with the others. Deleting a file deletes it from every bucket."
            : "For example at another provider. If one bucket is lost, the vault goes on with the other. \(BucketRemovalText.lastBucket)"
    }

    private func resume() {
        guard let resumable = operation?.resumable, let bucket = buckets.first(where: { $0.id == resumable.remoteID })
        else { return }
        present(.remove(bucket, resumable.choices))
    }
}

// MARK: - One bucket

private struct BucketSection: View {
    var vault: WsModel.Vault
    var bucket: VaultBucket
    var several: Bool
    /// Something on the vault's buckets is unfinished, so none can be removed.
    var isLocked: Bool
    var credential: WsModel.APIKey?
    var canManage: Bool
    var node: Node
    var queries: NodeQueries
    var onOpen: (BucketRefusal.Place) -> Void
    var present: (VaultBucketSheet) -> Void

    @State private var change: NodeMutation<Ws.Vault.Remote.Set>
    @State private var sync: NodeMutation<Ws.Storage.Vault.Sync>
    @State private var confirmsPause = false
    @State private var note: String?

    init(vault: WsModel.Vault, bucket: VaultBucket, several: Bool, isLocked: Bool, credential: WsModel.APIKey?,
         canManage: Bool, node: Node, queries: NodeQueries, onOpen: @escaping (BucketRefusal.Place) -> Void,
         present: @escaping (VaultBucketSheet) -> Void) {
        self.vault = vault
        self.bucket = bucket
        self.several = several
        self.isLocked = isLocked
        self.credential = credential
        self.canManage = canManage
        self.node = node
        self.queries = queries
        self.onOpen = onOpen
        self.present = present
        _change = State(initialValue: NodeMutation(Ws.Vault.Remote.Set.self, on: queries))
        _sync = State(initialValue: NodeMutation(Ws.Storage.Vault.Sync.self, on: queries))
    }

    private var state: BucketState { bucket.bucketState }
    private var provider: String? { bucket.providerName ?? credential?.provider }
    private var isBusy: Bool { change.isRunning || sync.isRunning }

    var body: some View {
        Section {
            LabeledContent("Bucket") {
                Text(bucket.bucket)
                    .fontDesign(.monospaced)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
            if let filling = BucketFilling(bucket, syncEnabled: vault.sync?.enabled) {
                BucketFillingView(filling: filling, bucket: bucket.bucket, isPaused: state == .paused)
            }
            if let fill = bucket.fill?.wrapped { LabeledContent("Files", value: fill.filesText) }
            LabeledContent("Last sync") { BucketSyncText(sync: bucket.lastSync) }
            LabeledContent("Access", value: bucket.access?.label ?? "Unknown")
            if several {
                LabeledContent("Tier of new files", value: BucketTier.title(bucket.storageTier, provider: provider))
                LabeledContent("Read from it", value: BucketReadOrder(bucket.readRank).label)
            }
            LabeledContent("Credential", value: credentialText)

            if let limit = BucketAccessLimit(bucket, vaultID: vault.id, several: several) {
                BucketAccessLimitView(limit: limit, canManage: canManage)
            }
            if let problem = bucket.syncProblem {
                Callout(tone: .danger, systemImage: "exclamationmark.triangle") {
                    Text("The last sync didn't finish").fontWeight(.semibold)
                    Text(problem).foregroundStyle(.fgMuted).textSelection(.enabled)
                }
            }
            if let error = change.error ?? sync.error {
                BucketFailureView(failure: .refused(error), vaultID: vault.id, node: node, onOpen: onOpen)
            }
            if state != .removing { actions }
        } header: {
            HStack(spacing: 8) {
                Text(provider ?? "Bucket")
                if several {
                    Text(bucket.name)
                        .font(.caption.monospaced())
                        .foregroundStyle(.fgSubtle)
                        .help("Its short name, for commands on the server")
                        .accessibilityLabel("Short name \(bucket.name)")
                }
                Spacer()
                StatusBadge(label: state.label, tone: state.tone, pulse: state.isMoving)
                    .accessibilityLabel("State: \(state.label)")
            }
        }
    }

    private var credentialText: String {
        guard let credential else { return "#\(bucket.apiKeyID)" }
        let region = credential.region
        return region.isEmpty || region == "auto" ? credential.name : "\(credential.name) · \(region)"
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if several, state != .paused {
                Button("Sync Now") { Task { await syncNow() } }
                    .accessibilityLabel("Sync \(bucket.bucket) now")
            }
            if canManage {
                if state == .paused {
                    Button("Resume") { Task { await setPaused(false) } }
                        .accessibilityLabel("Resume \(bucket.bucket)")
                } else {
                    Button("Pause…") { confirmsPause = true }
                        .accessibilityLabel("Pause \(bucket.bucket)")
                        // On the button, not the section: a form gives a section's modifiers to every row.
                        .confirmationDialog("Pause \(bucket.bucket)?", isPresented: $confirmsPause,
                                            titleVisibility: .visible) {
                            Button("Pause") { Task { await setPaused(true) } }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text(VaultBucket.pauseWarning(several: several))
                        }
                }
                if several {
                    Button("Settings…") { present(.settings(bucket)) }
                        .accessibilityLabel("Settings of \(bucket.bucket)")
                }
            }
            if isBusy {
                ProgressView().controlSize(.small)
            } else if let note {
                Text(note).font(.caption).foregroundStyle(.fgSubtle)
            }
            Spacer(minLength: 8)
            if several, canManage {
                Button("Remove…", role: .destructive) { present(.remove(bucket, .init())) }
                    .disabled(isLocked)
                    .help(isLocked ? "Something else on this vault's buckets isn't finished yet"
                        : "See what removing it means first. Nothing starts yet.")
                    .accessibilityLabel("Remove \(bucket.bucket)")
            }
        }
        .controlSize(.small)
        .disabled(isBusy)
    }

    private func setPaused(_ paused: Bool) async {
        note = nil
        sync.reset()
        if await change.run(bucket.pausePayload(paused, vaultID: vault.id)) != nil {
            note = paused ? "Paused" : "Resumed"
            queries.refreshBuckets()
        }
    }

    private func syncNow() async {
        note = nil
        change.reset()
        guard let answer = await sync.run(.init(id: vault.id, remoteID: .value(bucket.id))) else { return }
        note = answer.status == "rerun_queued" ? "A sync is running. Another one follows." : "Sync started"
        queries.refreshBuckets()
    }
}

private struct BucketFillingView: View {
    var filling: BucketFilling
    var bucket: String
    var isPaused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(filling.headline).foregroundStyle(.fgMuted)
                Spacer()
                Text(filling.percent).foregroundStyle(.fgSubtle).monospacedDigit()
            }
            ProgressView(value: filling.share)
                .progressViewStyle(.linear)
                .tint(isPaused ? StatusTone.warn.color : Color.accentFill)
            ForEach(filling.notes, id: \.self) { note in
                Text(note.text)
                    .font(.caption)
                    .foregroundStyle(note.isSerious ? StatusTone.danger.color : Color.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("How much of the vault \(bucket) holds")
        .accessibilityValue(([filling.percent, filling.headline] + filling.notes.map(\.text)).joined(separator: ". "))
    }
}

/// How the last sync with a bucket went.
struct BucketSyncText: View {
    var sync: BucketSync

    var body: some View {
        switch sync {
        case .never: Text("None yet")
        case .running(let since): Text("Running now").help("Since \(Self.moment(since))")
        case .succeeded(let at): Text(Format.relative(epoch: at)).help(Self.moment(at))
        case .stopped(let at): Text("Stopped \(Format.relative(epoch: at))").help(Self.moment(at))
        case .failed(let at):
            Text("Failed \(Format.relative(epoch: at))")
                .foregroundStyle(StatusTone.danger.color)
                .help(Self.moment(at))
        }
    }

    static func moment(_ epoch: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(epoch)).formatted(date: .abbreviated, time: .shortened)
    }
}

private struct BucketAccessLimitView: View {
    var limit: BucketAccessLimit
    var canManage: Bool

    var body: some View {
        Callout(tone: .warn, systemImage: "lock.trianglebadge.exclamationmark") {
            Text(limit.title).fontWeight(.semibold)
            Text(limit.text).foregroundStyle(.fgMuted)
            Text(origin).font(.caption).foregroundStyle(.fgSubtle)
            if canManage {
                Text("To allow everything again, run this on the server:")
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                CommandSnippet(command: limit.command)
                    .padding(.top, 2)
            }
        }
    }

    private var origin: String {
        var words = limit.reason.map { "Reason: \($0). " } ?? ""
        words += limit.setBy.map { "Set by \($0)" } ?? "Set"
        if let at = limit.setAt { words += ", \(BucketSyncText.moment(at))" }
        return limit.setBy == nil && limit.setAt == nil ? (limit.reason.map { "Reason: \($0)." } ?? "") : words + "."
    }
}

// MARK: - What runs

struct BucketOperationSection: View {
    var operation: BucketOperation
    var canManage: Bool
    /// Asks before it ends the operation.
    var onEnd: () -> Void
    var onResume: () -> Void

    private var isMove: Bool { operation.kind == .attach }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(operation.headline).foregroundStyle(.fg)
                    Spacer()
                    if let share = operation.share {
                        Text(share, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                            .foregroundStyle(.fgSubtle)
                            .monospacedDigit()
                    }
                }
                if let share = operation.share {
                    ProgressView(value: share)
                        .progressViewStyle(.linear)
                        .tint(operation.isStopped ? StatusTone.danger.color : Color.accentFill)
                        .accessibilityLabel("Progress")
                } else if !operation.isStopped {
                    ProgressView().progressViewStyle(.linear).accessibilityLabel("Working")
                }
            }
            LabeledContent("Bucket") {
                Text(operation.bucket).fontDesign(.monospaced).textSelection(.enabled)
            }
            if let progress = operation.progress {
                LabeledContent(isMove ? "Files uploaded" : "Files held on the server",
                               value: "\(progress.filesDone.formatted()) of \(progress.filesTotal.formatted()) · \(Format.bytes(progress.bytesDone)) of \(Format.bytes(progress.bytesTotal))")
                if let rate = progress.bytesPerSecond, rate > 0 {
                    LabeledContent("Rate", value: "\(Format.bytes(rate))/s"
                                   + (progress.etaSeconds.map { ", about \(Format.duration(seconds: $0)) left" } ?? ""))
                }
            }
            if let error = operation.error {
                Callout(tone: .danger, systemImage: "exclamationmark.triangle") {
                    Text(error).textSelection(.enabled)
                }
            }
            if let reason = operation.unpriced {
                Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                    Text("The server can't say what the upload costs").fontWeight(.semibold)
                    Text("So it uploaded nothing. Resume to start all the same.").foregroundStyle(.fgMuted)
                    Text(reason).font(.caption).foregroundStyle(.fgSubtle).textSelection(.enabled)
                }
            }
            if canManage, operation.isRemoval || isMove, operation.canAbort {
                HStack {
                    Spacer()
                    Button(isMove ? "Stop…" : "Keep the Bucket…", action: onEnd)
                    if operation.resumable != nil || operation.attachDraft != nil {
                        Button("Resume…", action: onResume)
                    }
                }
                .controlSize(.small)
            }
        } header: {
            HStack {
                Text("In progress")
                Spacer()
                StatusBadge(label: operation.badge, tone: operation.isStopped ? .danger : .info, pulse: !operation.isStopped)
            }
        } footer: {
            SettingFooter(text: operation.explanation)
        }
    }
}

/// How the last removal ended, in one line.
private struct BucketOutcomeLine: View {
    var outcome: BucketRemovalOutcome

    var body: some View {
        let when = outcome.at.map { " \(BucketSyncText.moment($0))" } ?? ""
        Label {
            Text(outcome.removed ? "Removed \(outcome.bucket)\(when). The bucket was left as it was."
                : "Removing \(outcome.bucket) was ended\(when). The vault kept the bucket.")
        } icon: {
            Image(systemName: outcome.removed ? "checkmark.circle" : "arrow.uturn.backward.circle")
        }
        .font(.callout)
        .foregroundStyle(.fgSubtle)
    }
}
