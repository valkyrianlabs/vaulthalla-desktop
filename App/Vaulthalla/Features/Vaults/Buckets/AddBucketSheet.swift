import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Giving a vault another bucket, in two steps: choose it, then see what filling it sends and costs before anything is
/// added (`vault.remote.add`: without `start` the bucket is listed and nothing is written). **Add Bucket** sends exactly
/// what was estimated and asks for an approval on this Mac.
struct AddBucketSheet: View {
    var vault: WsModel.Vault
    var buckets: [VaultBucket]
    var node: Node
    var queries: NodeQueries
    var onOpen: (BucketRefusal.Place) -> Void

    @State private var draft = NewBucketDraft()
    @State private var estimated: (payload: NewBucketDraft.Payload, estimate: BucketEstimate)?
    @State private var check: NodeMutation<Ws.Vault.Remote.Add>
    @State private var failure: BucketFailure?
    @State private var isAdding = false
    @State private var newCredential: NewCredentialRequest?

    private let credentials: NodeQuery<Ws.Storage.ApiKey.List>
    private let session: NodeQuery<Ws.Auth.IsAuthenticated>

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    init(vault: WsModel.Vault, buckets: [VaultBucket], node: Node, queries: NodeQueries,
         onOpen: @escaping (BucketRefusal.Place) -> Void) {
        self.vault = vault
        self.buckets = buckets
        self.node = node
        self.queries = queries
        self.onOpen = onOpen
        _check = State(initialValue: NodeMutation(Ws.Vault.Remote.Add.self, on: queries))
        credentials = queries.query(Ws.Storage.ApiKey.List.self)
        session = queries.query(Ws.Auth.IsAuthenticated.self)
    }

    private var refused: BucketRefusal? { .knownBeforeAdding(vault, buckets: buckets.count, oneRule: queries.hasHybridVaults) }
    private var taken: [String] { buckets.map(\.name) }
    private var payload: NewBucketDraft.Payload? { draft.estimatePayload(vaultID: vault.id, taken: taken) }

    var body: some View {
        MirrorActionSheet(systemImage: "externaldrive.badge.plus",
                          title: estimated == nil ? "Add a bucket to “\(vault.name)”" : "What adding this bucket does",
                          description: estimated != nil || refused != nil ? nil
                              : "It gets a full copy of the vault, encrypted, and stays up to date with it. You see what that costs before anything is sent.",
                          scrolls: false) {
            if let refused {
                BucketRefusalView(refusal: refused, onOpen: leave)
            } else {
                SheetScroll(maxHeight: 480) {
                    if let estimated {
                        BucketEstimateView(estimate: estimated.estimate)
                    } else {
                        BucketFields(draft: $draft, queries: queries, taken: taken,
                                     explainsRole: failure?.isUnreachable != true) { newCredential = .init(seed: $0) }
                            .disabled(check.isRunning)
                    }
                    BucketFailureView(failure: failure, vaultID: vault.id, node: node, onOpen: leave,
                                      onNewCredential: maySwitchCredential ? { newCredential = .init(seed: $0) } : nil)
                }
            }
        } buttons: {
            if refused != nil {
                MirrorCloseButton(label: "Close")
            } else if let estimated {
                Button("Back") {
                    self.estimated = nil
                    failure = nil
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isAdding)
                MirrorActionButton(label: "Add Bucket", running: isAdding) { Task { await add(estimated.payload) } }
            } else {
                MirrorCloseButton(label: "Cancel", disabled: check.isRunning)
                Button { Task { await estimate() } } label: {
                    HStack(spacing: 6) {
                        if check.isRunning { ProgressView().controlSize(.small) }
                        Text(check.isRunning ? "Checking the Bucket…" : "Check and Estimate")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(payload == nil || check.isRunning)
            }
        }
        .interactiveDismissDisabled(check.isRunning || isAdding || estimated != nil)
        .addsCredential($newCredential, to: $draft, queries: queries) { failure = nil }
        .onChange(of: draft) { if failure?.isUnreachable == true { failure = nil } }
        .observing(credentials)
        .observing(session)
    }

    /// While what was estimated is on screen, the credential belongs to it.
    private var maySwitchCredential: Bool {
        estimated == nil && session.value?.user.map { AccessActor($0).canAddCredentials } ?? true
    }

    private func explained(_ failure: BucketFailure, _ payload: NewBucketDraft.Payload) -> BucketFailure {
        failure.explained(bucket: payload.bucket,
                          credential: credentials.value?.keys.first { $0.apiKeyID == payload.apiKeyID })
    }

    private func leave(to place: BucketRefusal.Place) {
        dismiss()
        onOpen(place)
    }

    private func estimate() async {
        guard let payload else { return }
        failure = nil
        if let answer = await check.run(payload) {
            estimated = (payload, BucketEstimate(answer))
        } else if let error = check.error {
            failure = explained(.refused(error), payload)
        }
    }

    private func add(_ payload: NewBucketDraft.Payload) async {
        isAdding = true
        failure = nil
        defer { isAdding = false }
        let result = await model.bucketCommand(on: node, vaultID: vault.id) {
            await $0.add(payload, signer: $1, context: $2)
        }
        // Also after a refusal: another person may have changed the vault's buckets meanwhile.
        queries.refreshBuckets()
        switch result {
        case .success: dismiss()
        case .failure(let error): failure = explained(error.failure, payload)
        }
    }
}

/// What filling the bucket sends and costs, and what to know first.
struct BucketEstimateView: View {
    var estimate: BucketEstimate

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Once, at list prices")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
            Text(total)
                .font(.groupTitle)
                .foregroundStyle(.fg)
                .monospacedDigit()
            Text((estimate.unpricedReason.map { "\($0). " } ?? "")
                 + "Keeping the files there is billed every month on top, and isn't in this figure.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .accessibilityElement(children: .combine)

        DefinitionList(items: rows, monospacedValues: ["Bucket"], termWidth: 144)

        ForEach(estimate.warnings, id: \.self) { warning in
            Callout(tone: warning.isSerious ? .danger : .warn) {
                if let title = warning.title { Text(title).fontWeight(.semibold) }
                Text(warning.text).foregroundStyle(.fgMuted).textSelection(.enabled)
            }
        }
        Text("Nothing was sent yet. Adding the bucket asks for your approval on this Mac. The vault stays in use while it is filled.")
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
    }

    private var total: String {
        let text = BucketPrice.text(estimate.total, estimate.currency)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private var rows: [(term: String, value: String)] {
        let currency = estimate.currency
        var rows: [(term: String, value: String)] = [
            ("New bucket", estimate.provider),
            ("Bucket", estimate.bucket),
            ("Storage tier", BucketTier.title(estimate.storageTier, provider: estimate.provider)),
            ("Uploads", "\(BucketText.files(estimate.uploadFiles, estimate.uploadBytes)), \(BucketPrice.text(estimate.uploadCost, currency))"),
        ]
        if !estimate.downloads.isEmpty {
            rows.append(("Downloads first", estimate.downloads.map {
                "\(BucketText.files($0.files, $0.bytes)) from \($0.bucket), \(BucketPrice.text($0.cost, currency))"
            }.joined(separator: "\n")))
        }
        if estimate.checkFiles > 0 {
            rows.append(("Read back to check", "Up to \(BucketText.files(estimate.checkFiles, estimate.checkBytes))"))
        }
        return rows
    }
}

#if DEBUG
#Preview("Add a bucket (preview data)") {
    VaultBucketsPreviewData.sheet(.filling) { vault, buckets, node, queries in
        AddBucketSheet(vault: vault, buckets: Array(buckets.prefix(1)), node: node, queries: queries, onOpen: { _ in })
    }
}

#Preview("What adding costs (preview data)") {
    SheetScroll(maxHeight: 480) { BucketEstimateView(estimate: BucketEstimate(VaultBucketsPreviewData.estimate())) }
        .padding(24)
        .frame(width: 540)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
}
#endif
