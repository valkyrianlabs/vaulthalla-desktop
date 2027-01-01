import SwiftUI
import VHContract
import VHNodes

/// Which credential and bucket, its short name and the tier of the files sent there: the form of a vault's first bucket
/// and of every further one. Which credential to add is the sheet's to present (``SwiftUICore/View/addsCredential``).
struct BucketFields: View {
    @Binding var draft: NewBucketDraft
    var queries: NodeQueries
    /// The short names the vault's buckets have already; nil: the server names this one, so nothing is asked.
    var taken: [String]?
    /// Says what a credential's role in AWS covers; off while a refusal says it already.
    var explainsRole = true
    /// Adds a credential, for one bucket or for none in particular.
    var onNewCredential: (CredentialSeed?) -> Void

    var body: some View {
        let credentials = queries.query(Ws.Storage.ApiKey.List.self)
        let session = queries.query(Ws.Auth.IsAuthenticated.self)
        let vaults = queries.query(Ws.Storage.Vault.List.self)
        let keys = credentials.value?.keys ?? []
        let chosen = keys.first { $0.apiKeyID == draft.apiKeyID }
        let actor = session.value?.user.map(AccessActor.init)

        VStack(alignment: .leading, spacing: 14) {
            MirrorField(label: "Provider credential", hint: taken == nil ? "How the server signs in to the provider, such as AWS."
                            : "How the server signs in to the provider. A second provider needs one of its own.") {
                HStack(spacing: 8) {
                    Picker("Provider credential", selection: $draft.apiKeyID) {
                        if chosen == nil { Text(keys.isEmpty ? "None yet" : "Choose…").tag(draft.apiKeyID) }
                        ForEach(keys, id: \.apiKeyID) { key in
                            Text(key.provider.isEmpty ? key.name : "\(key.name) · \(key.provider)").tag(Int64?.some(key.apiKeyID))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                    if actor?.canAddCredentials ?? true {
                        Button("New Credential…") { onNewCredential(nil) }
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

            if let chosen, explainsRole {
                let others = SharedRoleHint.otherBuckets(of: chosen, besides: draft.trimmedBucket,
                                                         in: vaults.value?.vaults ?? [])
                if !others.isEmpty, let grant = RoleBucketGrant(credential: chosen, bucket: draft.trimmedBucket) {
                    Callout(tone: .info, systemImage: "key") {
                        Text(SharedRoleHint.text(chosen.name, bucket: draft.trimmedBucket, others: others))
                        BucketAccessWays(seed: CredentialSeed(bucket: draft.trimmedBucket, region: chosen.region),
                                         grant: grant, onNewCredential: actor?.canAddCredentials ?? true ? onNewCredential : nil)
                    }
                }
            }

            if let taken {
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
        .observing(vaults)
        .onChange(of: chosen?.provider) { old, new in
            // Another provider has other tiers. The list arriving isn't a choice.
            if old != nil, old != new { draft.storageTier = "" }
        }
        #if DEBUG
        // `-VHDebugBucketSheet first-credential` (DebugSnapshot).
        .task { if UserDefaults.standard.string(forKey: "VHDebugBucketSheet") == "first-credential" { onNewCredential(nil) } }
        #endif
    }
}

/// A credential to add from a bucket form.
struct NewCredentialRequest: Identifiable {
    let id = UUID()
    var seed: CredentialSeed?
}

extension View {
    /// Presents the credential sheet for `request`. The credential it adds is chosen right away, with the bucket its setup
    /// in AWS named; then `onAdded`.
    func addsCredential(_ request: Binding<NewCredentialRequest?>, to draft: Binding<NewBucketDraft>, queries: NodeQueries,
                        onAdded: @escaping () -> Void = {}) -> some View {
        vaulthallaSheet(item: request) { asked in
            CredentialSheet(mode: .create, queries: queries, seed: asked.seed) { key, bucket in
                draft.wrappedValue.apiKeyID = key.apiKeyID
                if !bucket.isEmpty { draft.wrappedValue.bucket = bucket }
                onAdded()
            }
            .environment(queries)
        }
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
