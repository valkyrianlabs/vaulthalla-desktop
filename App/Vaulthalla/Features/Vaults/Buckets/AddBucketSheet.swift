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
    @State private var addsCredential = false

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
    }

    private var refused: BucketRefusal? { .knownBeforeAdding(vault, buckets: buckets.count) }
    private var taken: [String] { buckets.map(\.name) }
    private var payload: NewBucketDraft.Payload? { draft.estimatePayload(vaultID: vault.id, taken: taken) }

    var body: some View {
        MirrorActionSheet(systemImage: "externaldrive.badge.plus",
                          title: estimated == nil ? "Add a bucket to “\(vault.name)”" : "What adding this bucket does",
                          description: estimated != nil || refused != nil ? nil
                              : "It gets a full copy of the vault, encrypted, and stays up to date with it. You see what that costs before anything is sent.") {
            if let refused {
                BucketRefusalView(refusal: refused, onOpen: leave)
            } else {
                BucketSheetScroll {
                    if let estimated {
                        BucketEstimateView(estimate: estimated.estimate)
                    } else {
                        BucketFields(draft: $draft, queries: queries, taken: taken) { addsCredential = true }
                            .disabled(check.isRunning)
                    }
                    BucketFailureView(failure: failure, vaultID: vault.id, node: node, onOpen: leave)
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
        .sheet(isPresented: $addsCredential) {
            CredentialSheet(mode: .create, queries: queries)
                .environment(queries)
        }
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
            failure = .refused(error)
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
        case .failure(let error): failure = error.failure
        }
    }
}

/// Which credential and bucket, its short name and the tier of the files sent there.
private struct BucketFields: View {
    @Binding var draft: NewBucketDraft
    var queries: NodeQueries
    var taken: [String]
    var onNewCredential: () -> Void

    var body: some View {
        let credentials = queries.query(Ws.Storage.ApiKey.List.self)
        let session = queries.query(Ws.Auth.IsAuthenticated.self)
        let keys = credentials.value?.keys ?? []
        let chosen = keys.first { $0.apiKeyID == draft.apiKeyID }
        let actor = session.value?.user.map(AccessActor.init)

        VStack(alignment: .leading, spacing: 14) {
            MirrorField(label: "Provider credential", hint: "How the server signs in to the provider. A second provider needs one of its own.") {
                HStack(spacing: 8) {
                    Picker("Provider credential", selection: $draft.apiKeyID) {
                        if chosen == nil { Text(keys.isEmpty ? "None yet" : "Choose…").tag(draft.apiKeyID) }
                        ForEach(keys, id: \.apiKeyID) { key in
                            Text(key.provider.isEmpty ? key.name : "\(key.name) · \(key.provider)").tag(Int64?.some(key.apiKeyID))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                    if actor?.hasAny(["admin.keys.api.self.create", "admin.keys.api.user.create",
                                      "admin.keys.api.admin.create"]) ?? true {
                        Button("New Credential…", action: onNewCredential)
                    }
                }
            }
            if let error = credentials.error {
                InlineProblem(error: error, subject: "provider credentials")
            }

            MirrorField(label: "Bucket", hint: "It must be empty, and no other vault may use it.") {
                HStack(spacing: 8) {
                    TextField("Bucket", text: $draft.bucket, prompt: Text("bucket-name"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Bucket")
                    if let chosen, chosen.adminEnabled, actor?.has("admin.upstream.view") ?? true {
                        BucketMenu(queries: queries, apiKeyID: chosen.apiKeyID, bucket: $draft.bucket)
                            .id(chosen.apiKeyID)
                    }
                }
            }

            MirrorField(label: "Short name",
                        hint: "What to call it here and in commands. Empty uses the provider's, such as b2. It can't be changed later.",
                        error: draft.nameProblem(taken: taken)) {
                TextField("Short name", text: $draft.name)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .fontDesign(.monospaced)
                    .frame(maxWidth: 320)
                    .accessibilityLabel("Short name")
            }

            if let tiers = BucketTier.choices(provider: chosen?.provider) {
                MirrorField(label: "Storage tier", hint: BucketTier.hint(draft.storageTier, provider: chosen?.provider)) {
                    Picker("Storage tier", selection: $draft.storageTier) {
                        ForEach(tiers) { Text($0.title).tag($0.id) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                }
            }
        }
        .observing(credentials)
        .observing(session)
        .onChange(of: draft.apiKeyID) { _, _ in draft.storageTier = "" }
    }
}

/// The account's own buckets, to pick instead of typing: those no vault uses and nothing protects.
private struct BucketMenu: View {
    var queries: NodeQueries
    var apiKeyID: Int64
    @Binding var bucket: String

    var body: some View {
        let inventory = queries.query(Ws.Upstream.Bucket.List.self, .init(apiKeyID: apiKeyID, max: .value(1000)))
        let free = (inventory.value?.inventory.buckets ?? []).filter { !$0.isProtected && ($0.vaultID ?? 0) == 0 }
        Menu("Choose…") {
            ForEach(free, id: \.name) { item in
                Button(item.region.map { "\(item.name) · \($0)" } ?? item.name) { bucket = item.name }
            }
        }
        .fixedSize()
        .disabled(free.isEmpty)
        .help(inventory.value != nil && free.isEmpty ? "This account has no bucket that is free to use"
            : "Choose one of the account's buckets")
        .observing(inventory)
    }
}

/// What filling the bucket sends and costs, and what to know first.
struct BucketEstimateView: View {
    var estimate: BucketEstimate

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Once, at list prices")
                .font(.caption)
                .foregroundStyle(.fgSubtle)
            Text(total)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.fg)
                .monospacedDigit()
            Text((estimate.unpricedReason.map { "\($0). " } ?? "")
                 + "Keeping the files there is billed every month on top, and isn't in this figure.")
                .font(.caption)
                .foregroundStyle(.fgSubtle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .accessibilityElement(children: .combine)

        DefinitionList(items: rows, monospacedValues: ["Bucket"], termWidth: 130)

        ForEach(estimate.warnings, id: \.self) { warning in
            Callout(tone: warning.isSerious ? .danger : .warn, systemImage: "exclamationmark.triangle") {
                if let title = warning.title { Text(title).fontWeight(.semibold) }
                Text(warning.text).foregroundStyle(.fgMuted).textSelection(.enabled)
            }
        }
        Text("Nothing was sent yet. Adding the bucket asks for your approval on this Mac. The vault stays in use while it is filled.")
            .font(.callout)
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
    BucketSheetScroll { BucketEstimateView(estimate: BucketEstimate(VaultBucketsPreviewData.estimate())) }
        .padding(24)
        .frame(width: 540)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
}
#endif
