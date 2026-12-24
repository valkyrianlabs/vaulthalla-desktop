import SwiftUI
import VHContract
import VHNodes

/// Which credential and bucket, its short name and the tier of the files sent there: the form of a vault's first bucket
/// and of every further one. A credential added from here is chosen right away, with the bucket its setup in AWS named.
struct BucketFields: View {
    @Binding var draft: NewBucketDraft
    var queries: NodeQueries
    /// The short names the vault's buckets have already; nil: the server names this one, so nothing is asked.
    var taken: [String]?

    @State private var addsCredential = false

    var body: some View {
        let credentials = queries.query(Ws.Storage.ApiKey.List.self)
        let session = queries.query(Ws.Auth.IsAuthenticated.self)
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
                    if actor?.hasAny(["admin.keys.api.self.create", "admin.keys.api.user.create",
                                      "admin.keys.api.admin.create"]) ?? true {
                        Button("New Credential…") { addsCredential = true }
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
        .onChange(of: chosen?.provider) { old, new in
            // Another provider has other tiers. The list arriving isn't a choice.
            if old != nil, old != new { draft.storageTier = "" }
        }
        .sheet(isPresented: $addsCredential) {
            CredentialSheet(mode: .create, queries: queries) { key, bucket in
                draft.apiKeyID = key.apiKeyID
                if !bucket.isEmpty { draft.bucket = bucket }
            }
            .environment(queries)
        }
        #if DEBUG
        // `-VHDebugBucketSheet first-credential` (DebugSnapshot).
        .task { addsCredential = UserDefaults.standard.string(forKey: "VHDebugBucketSheet") == "first-credential" }
        #endif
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
