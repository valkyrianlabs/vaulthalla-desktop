import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Vault Settings › Storage for a vault that is only on the server, on a node that can move it to a bucket
/// (`vault.remote.attach`): adding the first bucket, how far that is, and resuming or ending it. The server goes on by
/// itself, so closing this and coming back later shows the same. When the vault has switched, the settings show the
/// Storage tab of every vault in a bucket (``VaultBucketsTab``).
struct VaultFirstBucketTab: View {
    var vault: WsModel.Vault
    var node: Node
    var queries: NodeQueries
    var manage: SettingAvailability
    /// Opened to add a bucket: the sheet comes up at once.
    var opensAdding = false
    var onOpen: (BucketRefusal.Place) -> Void

    private enum Sheet: Identifiable {
        case add
        case resume(BucketOperation)
        case end(BucketOperation)

        var id: String {
            switch self {
            case .add: "add"
            case .resume: "resume"
            case .end: "end"
            }
        }
    }

    @State private var sheet: Sheet?
    /// Where a sheet sends the person, once it has closed.
    @State private var place: BucketRefusal.Place?
    @State private var hasOpened = false

    var body: some View {
        let status = queries.query(Ws.Vault.Remote.Status.self, .init(vaultID: .value(vault.id)))
        let stats = queries.query(Ws.Stats.Vault.self, .init(vaultID: vault.id))
        let answer = status.value?.vaults.first
        let operation = BucketOperation(answer)

        Form {
            if let reason = manage.reason {
                Section {
                    Callout(tone: .info, systemImage: "lock") { Text(reason) }
                }
            }
            if let operation {
                BucketOperationSection(operation: operation, canManage: manage.isAvailable,
                                       onEnd: { sheet = .end(operation) }, onResume: { sheet = .resume(operation) })
            } else if case .stopped(let bucket, let at)? = BucketAttachOutcome(answer) {
                Section {
                    Label("Adding \(bucket) was ended\(at.map { " \(BucketSyncText.moment($0))" } ?? ""). What was uploaded was deleted.",
                          systemImage: "arrow.uturn.backward.circle")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
            }

            Section {
                LabeledContent("Kept on", value: "\(node.displayName) only")
                if let capacity = stats.value?.stats.capacity {
                    LabeledContent("Files", value: BucketText.files(capacity.fileCount, capacity.logicalSize))
                }
                if let error = status.error ?? status.refreshError {
                    InlineProblem(error: error, subject: "this vault's storage")
                } else if manage.isAvailable, status.value != nil, operation == nil {
                    LabeledContent("A copy in a bucket") {
                        Button("Add a Bucket…") { sheet = .add }
                    }
                }
            } header: {
                Text("Where the files are")
            } footer: {
                SettingFooter(text: "A bucket at a provider such as AWS, Cloudflare or Backblaze gets every file, encrypted. The vault then survives the loss of this server, and you can free the server's disk of files you rarely open.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(maxHeight: .infinity, alignment: .top)
        .observing(stats)
        .task(id: operation?.isWorking ?? false) {
            await status.observe(polling: operation?.isWorking == true ? .seconds(3) : .seconds(30))
        }
        // The vault switched: it is an S3 vault from now on, for every view that shows it.
        .onChange(of: answer?.type) { _, type in
            if type == WsModel.Vault.TypeValue.s3 { queries.refreshBuckets() }
        }
        .task(id: status.value != nil) {
            guard opensAdding, !hasOpened, status.value != nil else { return }
            hasOpened = true
            if manage.isAvailable, operation == nil { sheet = .add }
        }
        .vaulthallaSheet(item: $sheet, onDismiss: leave) { sheet in
            Group {
                switch sheet {
                case .add:
                    FirstBucketSheet(vault: vault, node: node, queries: queries, onOpen: { place = $0 })
                case .resume(let stopped):
                    FirstBucketSheet(vault: vault, node: node, queries: queries, stopped: stopped, onOpen: { place = $0 })
                case .end(let operation):
                    EndBucketOperationSheet(vault: vault, operation: operation, node: node, queries: queries,
                                            onOpen: { place = $0 })
                }
            }
            .environment(queries)
        }
        #if DEBUG
        .task { await openDebugSheet(status) }
        #endif
    }

    private func leave() {
        guard let place else { return }
        self.place = nil
        onOpen(place)
    }

    #if DEBUG
    /// `-VHDebugBucketSheet first|first-form|first-credential|first-review|first-resume|first-end` opens that sheet (DebugSnapshot).
    private func openDebugSheet(_ status: NodeQuery<Ws.Vault.Remote.Status>) async {
        guard let wanted = UserDefaults.standard.string(forKey: "VHDebugBucketSheet"), wanted.hasPrefix("first") else { return }
        while status.value == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        let operation = BucketOperation(status.value?.vaults.first)
        sheet = switch wanted {
        case "first-resume": operation.map { .resume($0) }
        case "first-end": operation.map { .end($0) }
        default: .add
        }
    }
    #endif
}

/// The vault inspector's Storage section for a vault that is only on the server: that it is, or how far its move to a
/// bucket is.
struct VaultFirstBucketSummary: View {
    var vaultID: Int64
    var node: Node
    var queries: NodeQueries
    /// Opens the vault's settings on its storage; `true` with the sheet that adds a bucket.
    var onOpen: (Bool) -> Void

    var body: some View {
        let status = queries.query(Ws.Vault.Remote.Status.self, .init(vaultID: .value(vaultID)))
        let session = queries.query(Ws.Auth.IsAuthenticated.self)
        let answer = status.value?.vaults.first
        let operation = BucketOperation(answer)
        let canManage = SettingAvailability.buckets(session.value?.user.map(AccessActor.init)).isAvailable

        VStack(alignment: .leading, spacing: 8) {
            InlineQuery(query: status, subject: "this vault's storage") { _ in
                if let operation {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(operation.headline).foregroundStyle(.fg)
                        Spacer(minLength: 4)
                        StatusBadge(label: operation.isStopped ? "Stopped" : "Adding a bucket",
                                    tone: operation.isStopped ? .danger : .info)
                    }
                    Text(operation.bucket)
                        .font(.secondaryCode)
                        .foregroundStyle(.fgSubtle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let share = operation.share {
                        ProgressView(value: share)
                            .progressViewStyle(.linear)
                            .tint(operation.isStopped ? StatusTone.danger.color : Color.accentFill)
                            .accessibilityLabel("Progress")
                    }
                    Button(operation.isStopped ? "See Why…" : "Show Progress…") { onOpen(false) }
                        .controlSize(.small)
                } else {
                    Text("Only on \(node.displayName), in no bucket.").foregroundStyle(.fgMuted)
                    if canManage {
                        Button("Add a Bucket…") { onOpen(true) }.controlSize(.small)
                    }
                }
            }
        }
        .font(.bodyText)
        .observing(session)
        .task(id: operation?.isWorking ?? false) {
            await status.observe(polling: operation?.isWorking == true ? .seconds(5) : .seconds(30))
        }
        .onChange(of: answer?.type) { _, type in
            if type == WsModel.Vault.TypeValue.s3 { queries.refreshBuckets() }
        }
    }
}

/// Settings › Storage, for a while after the vault got its first bucket: where its files are now, and where to say
/// which of them stay on the server.
struct AttachedVaultNote: View {
    var vault: WsModel.Vault
    var tier: String?
    /// Opens Server Space; nil on a node without it.
    var onServerSpace: (() -> Void)?

    var body: some View {
        Callout(tone: .ok, systemImage: "checkmark.icloud") {
            Text(AttachedVaultText.title).fontWeight(.semibold)
            Text(AttachedVaultText.text(strategy: vault.sync?.strategy, isArchive: BucketTier.isArchive(tier)))
                .foregroundStyle(.fgMuted)
                .fixedSize(horizontal: false, vertical: true)
            if let onServerSpace {
                Button("Open Server Space", action: onServerSpace)
                    .buttonStyle(.link)
            }
        }
    }
}

#if DEBUG
#Preview("Only on the server (preview data)") {
    VaultBucketsPreviewData.sheet(.ready) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("Moving to its first bucket (preview data)") {
    VaultBucketsPreviewData.sheet(.moving) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("The move stopped (preview data)") {
    VaultBucketsPreviewData.sheet(.moveStopped) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("Just moved (preview data)") {
    VaultBucketsPreviewData.sheet(.moved) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}
#endif
