import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Giving a vault that is only on the server its first bucket (`vault.remote.attach`), in two steps: choose the bucket,
/// then read what that means. **Start** asks for an approval on this Mac; the server checks the vault and the bucket
/// before it, so what it refuses costs no approval and changes nothing. One that stopped is taken up again from the
/// second step, as it was started.
struct FirstBucketSheet: View {
    var vault: WsModel.Vault
    var node: Node
    var queries: NodeQueries
    /// The stopped one to go on with; nil starts one.
    var stopped: BucketOperation?
    var onOpen: (BucketRefusal.Place) -> Void

    @State private var draft: NewBucketDraft
    @State private var isReviewing: Bool
    @State private var acceptsUnpriced: Bool
    @State private var pricing = PricingChoice.sovereign
    /// The server refused this account's answer about prices, so it isn't asked again.
    @State private var pricingRefused = false
    @State private var failure: BucketFailure?
    /// How often the server refused, to bring each refusal into view.
    @State private var refusals = 0
    @State private var isStarting = false
    @State private var newCredential: NewCredentialRequest?

    private let keys: NodeQuery<Ws.Vault.Keys.Status>
    private let stats: NodeQuery<Ws.Stats.Vault>
    private let credentials: NodeQuery<Ws.Storage.ApiKey.List>
    private let session: NodeQuery<Ws.Auth.IsAuthenticated>
    private let pricingSource: NodeQuery<Ws.Pricing.Source.Get>
    private let catalog: NodeQuery<Ws.Pricing.Status>

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    init(vault: WsModel.Vault, node: Node, queries: NodeQueries, stopped: BucketOperation? = nil,
         onOpen: @escaping (BucketRefusal.Place) -> Void) {
        self.vault = vault
        self.node = node
        self.queries = queries
        self.stopped = stopped
        self.onOpen = onOpen
        _draft = State(initialValue: stopped?.attachDraft ?? NewBucketDraft())
        _isReviewing = State(initialValue: stopped != nil)
        _acceptsUnpriced = State(initialValue: false)
        keys = queries.query(Ws.Vault.Keys.Status.self, .init(vaultID: .value(vault.id)))
        stats = queries.query(Ws.Stats.Vault.self, .init(vaultID: vault.id))
        credentials = queries.query(Ws.Storage.ApiKey.List.self)
        session = queries.query(Ws.Auth.IsAuthenticated.self)
        pricingSource = queries.query(Ws.Pricing.Source.Get.self)
        catalog = queries.query(Ws.Pricing.Status.self)
    }

    private var refused: BucketRefusal? {
        .knownBeforeAttaching(keys.value?.vaults.first { $0.vaultID == vault.id }, vaultID: vault.id)
    }

    private var credential: WsModel.APIKey? { credentials.value?.keys.first { $0.apiKeyID == draft.apiKeyID } }

    /// A stopped one goes on with the credential it was started with.
    private var maySwitchCredential: Bool {
        stopped == nil && session.value?.user.map { AccessActor($0).canAddCredentials } ?? true
    }

    /// The credential doesn't get to the bucket: until that is settled, nothing else in the review matters.
    private var isUnreachable: Bool { failure?.isUnreachable == true }

    // MARK: Cost

    /// Only a super admin may say where prices come from (the server refuses anyone else).
    private var maySetPricing: Bool { session.value?.user.map { AccessActor($0).isSuperAdmin } == true }

    private var pricingLookup: PricingSourceLookup {
        PricingSourceLookup(support: queries.supports(command: .pricingSourceGet), value: pricingSource.value?.source,
                            error: pricingSource.error)
    }

    private var asksPricing: Bool {
        !pricingRefused && PricingSourceQuestion.shouldAsk(lookup: pricingLookup, isS3: true, maySet: maySetPricing)
    }

    private var cost: AttachCost {
        if let reason = stopped?.unpriced { return .unknown(reason: "This server found no price (\(reason)).") }
        return AttachCost(tier: draft.storageTier, provider: credential?.provider, source: pricingLookup.facts,
                          catalog: catalog.value.map { PricingCatalogFacts($0.status) })
    }

    private var payload: Ws.Vault.Remote.Attach.Payload? {
        draft.attachPayload(vaultID: vault.id, acceptUnpriced: acceptsUnpriced, pricing: asksPricing ? pricing : nil)
    }

    // MARK: Body

    var body: some View {
        MirrorActionSheet(systemImage: "externaldrive.badge.icloud", title: title, description: explanation, scrolls: false) {
            if let refused {
                BucketRefusalView(refusal: refused, onOpen: leave)
            } else {
                SheetScroll(maxHeight: 560, top: refusals) {
                    BucketFailureView(failure: failure, vaultID: vault.id, node: node, onOpen: leave,
                                      onNewCredential: maySwitchCredential ? { newCredential = .init(seed: $0) } : nil)
                    if isReviewing {
                        review.disabled(isStarting)
                    } else {
                        BucketFields(draft: $draft, queries: queries) { newCredential = .init(seed: $0) }
                    }
                }
                // Below what scrolls: Start may wait for it.
                if isReviewing, !isUnreachable {
                    Toggle(AttachCost.acceptance, isOn: $acceptsUnpriced).disabled(isStarting)
                }
            }
        } buttons: {
            buttons
        }
        .interactiveDismissDisabled(isStarting || isReviewing)
        .addsCredential($newCredential, to: $draft, queries: queries) { failure = nil }
        .observing(stats)
        .observing(credentials)
        .observing(session)
        .task {
            // A backup made a moment ago has to count.
            keys.invalidate()
            await keys.observe(polling: .seconds(10))
        }
        .task(id: queries.supports(command: .pricingSourceGet)) {
            if queries.supports(command: .pricingSourceGet) == .yes { await pricingSource.observe() }
        }
        .task(id: queries.supports(command: .pricingStatus)) {
            if queries.supports(command: .pricingStatus) == .yes { await catalog.observe() }
        }
        #if DEBUG
        .task { await debugPrepare() }
        #endif
    }

    private var title: String {
        if stopped != nil { return "Go on adding the bucket to “\(vault.name)”" }
        return isReviewing ? "Before “\(vault.name)” gets its bucket" : "Add a bucket to “\(vault.name)”"
    }

    private var explanation: String? {
        if refused != nil || isUnreachable { return nil }
        if isReviewing {
            return AttachReview.steps + (stopped == nil
                ? " Nothing was sent yet: starting asks for your approval on this Mac." : " Resuming asks for your approval on this Mac.")
        }
        return "The bucket gets every file, encrypted. The vault stays in use meanwhile, and its files stay on the server too."
    }

    @ViewBuilder
    private var buttons: some View {
        if refused != nil {
            MirrorCloseButton(label: "Close")
        } else if isReviewing {
            if stopped == nil {
                Button("Back") {
                    isReviewing = false
                    failure = nil
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isStarting)
            } else {
                MirrorCloseButton(label: "Cancel", disabled: isStarting)
            }
            MirrorActionButton(label: isStarting ? "Checking the Bucket…" : isUnreachable ? "Try Again"
                                   : stopped == nil ? "Start" : "Resume",
                               running: isStarting,
                               enabled: payload != nil && (acceptsUnpriced || !cost.needsAcceptance)) {
                Task { await start() }
            }
        } else {
            MirrorCloseButton(label: "Cancel")
            Button("Continue") { isReviewing = true }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(payload == nil)
        }
    }

    // MARK: Review

    @ViewBuilder
    private var review: some View {
        let review = AttachReview(tier: draft.storageTier, provider: credential?.provider)
        DefinitionList(items: rows, monospacedValues: ["Bucket"], termWidth: 144)
        if !isUnreachable {
            ForEach(review.warnings, id: \.self) { AttachWarningView(warning: $0) }
            if let afterwards = review.afterwards {
                Text(afterwards)
                    .font(.secondaryText)
                    .foregroundStyle(.fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if asksPricing { pricingQuestion }
            costBox
        }
    }

    private var rows: [(term: String, value: String)] {
        var rows: [(term: String, value: String)] = [
            ("Provider", credential?.provider ?? "not available"),
            ("Credential", credential?.name ?? draft.apiKeyID.map { "#\($0)" } ?? "not available"),
            ("Bucket", draft.trimmedBucket),
            ("Storage tier", BucketTier.title(draft.storageTier, provider: credential?.provider)),
        ]
        if let capacity = stats.value?.stats.capacity {
            rows.append(("Uploads", BucketText.files(capacity.fileCount, capacity.logicalSize)))
        }
        return rows
    }

    private var costBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What the upload costs").fontWeight(.semibold)
            Text(cost.text).foregroundStyle(.fgMuted)
            Text("The provider also bills the files every month while they are in the bucket.").foregroundStyle(.fgMuted)
            if credential?.provider == WsModel.APIKey.Provider.aws {
                Link("Amazon S3 Prices", destination: AttachCost.awsPrices)
            }
        }
        .font(.bodyText)
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
    }

    /// The question every flow asks that gives a server its first S3 storage (the web console's words).
    private var pricingQuestion: some View {
        MirrorField(label: PricingSourceCopy.legend, hint: PricingSourceCopy.noBudgets) {
            Picker(PricingSourceCopy.legend, selection: $pricing) {
                ForEach(PricingChoice.allCases) { choice in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.title)
                        Text(choice.hint)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .tag(choice)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
    }

    // MARK: Start

    private func leave(to place: BucketRefusal.Place) {
        dismiss()
        onOpen(place)
    }

    private func start() async {
        guard let payload else { return }
        isStarting = true
        // What is wrong with the bucket stays while it is tried again.
        if !isUnreachable { failure = nil }
        defer { isStarting = false }
        let result = await model.bucketCommand(on: node, vaultID: vault.id) {
            await $0.attach(payload, signer: $1, context: $2)
        }
        queries.refreshBuckets()
        if payload.pricingSource != nil { queries.invalidate(prefix: "pricing") }
        switch result {
        case .success: dismiss()
        case .failure(let error):
            if case .refused(let refusal) = error.failure {
                // Listing a bucket can outlast the wait for the answer: it may have started all the same.
                if QueryProblem(refusal) == .noAnswerYet, await hasStarted() { return dismiss() }
                if PricingSourceQuestion.refusedAnswer(refusal, sentAnswer: payload.pricingSource != nil) {
                    pricingRefused = true
                }
            }
            failure = error.failure.explained(bucket: payload.bucket, credential: credential)
            refusals += 1
        }
    }

    private func hasStarted() async -> Bool {
        let answer = try? await model.transport(for: node.id)?
            .send(Ws.Vault.Remote.Status.self, payload: .init(vaultID: .value(vault.id)))
        return BucketOperation(answer?.vaults.first).map { !$0.isStopped } ?? false
    }

    #if DEBUG
    /// `-VHDebugBucketSheet first-form|first-review|first-denied|first-nowhere|first-seeded` fills the form in for a render
    /// (DebugSnapshot): the last three are refused by AWS, for the role and for the name, and set up a credential instead.
    private func debugPrepare() async {
        let wanted = UserDefaults.standard.string(forKey: "VHDebugBucketSheet") ?? ""
        guard stopped == nil, ["form", "review", "denied", "nowhere", "seeded"].map({ "first-\($0)" }).contains(wanted)
        else { return }
        while credentials.value == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        draft.apiKeyID = 3
        draft.bucket = "family-photos-archive"
        try? await Task.sleep(for: .milliseconds(200))
        draft.storageTier = "deep_archive"
        isReviewing = wanted != "first-form"
        if wanted == "first-denied" || wanted == "first-nowhere" {
            acceptsUnpriced = true
            let answer = wanted == "first-denied" ? "HTTP 403 AccessDenied: Access Denied" : "HTTP 404 NoSuchBucket: None"
            failure = BucketFailure.refused(.refused(code: "bucket_listing_failed", message: answer))
                .explained(bucket: draft.bucket, credential: credential)
        }
        if wanted == "first-seeded" { newCredential = .init(seed: .init(bucket: draft.bucket, region: "us-west-2", createsBucket: true)) }
    }
    #endif
}

private struct AttachWarningView: View {
    var warning: AttachReview.Warning

    private var symbol: String {
        if case .archive = warning { return "archivebox" }
        return "exclamationmark.triangle"
    }

    var body: some View {
        Callout(tone: .warn, systemImage: symbol) {
            if let title = warning.title { Text(title).fontWeight(.semibold) }
            ForEach(warning.paragraphs, id: \.self) {
                Text($0)
                    .foregroundStyle(.fgMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#if DEBUG
#Preview("A vault's first bucket (preview data)") {
    VaultBucketsPreviewData.sheet(.ready) { vault, _, node, queries in
        FirstBucketSheet(vault: vault, node: node, queries: queries, onOpen: { _ in })
    }
}

#Preview("A key without a backup (preview data)") {
    VaultBucketsPreviewData.sheet(.missing) { vault, _, node, queries in
        FirstBucketSheet(vault: vault, node: node, queries: queries, onOpen: { _ in })
    }
}
#endif
