import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Adds a provider credential (`storage.apiKey.add`) or edits one in place (`storage.apiKey.update`, sending only
/// what changed). The secret is typed once into a secure field, sent, and cleared from the form right after; it is
/// never shown, logged or read back. Editing with an empty secret keeps the stored one. An AWS credential can sign in
/// with IAM Roles Anywhere instead, which has no secret (``AwsSetupFields``). The rules are ``CredentialDraft``'s.
struct CredentialSheet: View {
    enum Mode: Identifiable {
        case create
        case edit(WsModel.APIKey)

        var id: String {
            switch self {
            case .create: "new"
            case .edit(let key): "edit-\(key.apiKeyID)"
            }
        }
    }

    var mode: Mode
    /// What was added, and the bucket its setup in AWS covers ("" for none): for a form that goes on with it.
    var onAdded: ((WsModel.APIKey, String) -> Void)?

    private typealias Provider = Ws.Storage.ApiKey.Add.Payload.Provider

    private let queries: NodeQueries
    @State private var draft: CredentialDraft
    @State private var secret = ""
    @State private var add: NodeMutation<Ws.Storage.ApiKey.Add>
    @State private var update: NodeMutation<Ws.Storage.ApiKey.Update>
    @Environment(\.dismiss) private var dismiss

    /// - Parameter seed: the bucket a new AWS credential is for.
    init(mode: Mode, queries: NodeQueries, seed: CredentialSeed? = nil,
         onAdded: ((WsModel.APIKey, String) -> Void)? = nil) {
        self.mode = mode
        self.onAdded = onAdded
        self.queries = queries
        let key: WsModel.APIKey? = if case .edit(let key) = mode { key } else { nil }
        let hasSetup = Self.hasSetup(queries)
        _draft = State(initialValue: seed.map { CredentialDraft($0, rolesAnywhereAvailable: hasSetup) }
            ?? CredentialDraft(editing: key, rolesAnywhereAvailable: hasSetup))
        _add = State(initialValue: NodeMutation(Ws.Storage.ApiKey.Add.self, on: queries, invalidating: ["storage.apiKey"]))
        _update = State(initialValue: NodeMutation(Ws.Storage.ApiKey.Update.self, on: queries,
                                                   invalidating: ["storage.apiKey", "storage.vault"]))
    }

    /// Only a node that says it has `aws.setup` takes Roles Anywhere; any other keeps the access key form.
    private static func hasSetup(_ queries: NodeQueries) -> Bool { queries.supports(command: .awsSetup) == .yes }

    private var original: WsModel.APIKey? { draft.original }

    private var running: Bool { add.isRunning || update.isRunning }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                    Picker("Provider", selection: $draft.provider) {
                        if draft.provider.isEmpty { Text("Choose…").tag("") }
                        ForEach(providers, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Endpoint URL", text: $draft.endpoint, prompt: Text(hint.endpoint))
                        .autocorrectionDisabled()
                    TextField("Region", text: $draft.region, prompt: Text(hint.region))
                        .autocorrectionDisabled()
                } header: {
                    Text(original.map { "Edit “\($0.name)”" } ?? "Add a provider credential")
                } footer: {
                    if !draft.endpoint.allSatisfy(\.isWhitespace), !draft.endpointValid {
                        Text("Use the provider's full S3 API URL, such as https://s3.us-east-1.amazonaws.com.")
                            .foregroundStyle(StatusTone.danger.color)
                    } else {
                        Text(footer)
                            .foregroundStyle(.fgSubtle)
                    }
                }

                if draft.offersSignIn { AwsSignInSection(signIn: $draft.signIn) }
                if draft.usesRolesAnywhere {
                    AwsSetupFields(arns: $draft.arns, request: draft.setup, missing: draft.setupMissing,
                                   name: original == nil ? draft.trimmedName : nil, stored: original?.rolesAnywhere,
                                   hint: AwsSignInCopy.bucketHint, queries: queries) {
                        TextField("Bucket", text: $draft.bucket, prompt: Text(original == nil ? "bucket-name" : "Optional"))
                            .autocorrectionDisabled()
                        Toggle("Create this bucket in AWS", isOn: $draft.createBucket)
                            .disabled(draft.trimmedBucket.isEmpty)
                    }
                } else {
                    Section {
                        TextField("Access key ID", text: $draft.accessKey)
                            .autocorrectionDisabled()
                        SecureField(draft.needsSecret ? "Secret access key" : "New secret access key", text: $secret,
                                    prompt: Text(draft.needsSecret ? "Required" : "Unchanged"))
                    } header: {
                        Text("Access key")
                    } footer: {
                        Text(draft.needsSecret
                             ? "The secret is sent to the node once and never shown again."
                             : "Leave the secret empty to keep the stored one. Type a new one only to rotate it.")
                            .foregroundStyle(.fgSubtle)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(running)

            MutationError(error: add.error ?? update.error)
                .padding(.horizontal, 20)

            HStack {
                if running {
                    ProgressView().controlSize(.small)
                    Text(original == nil ? "Checking with the provider…" : "Saving…")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(original == nil ? "Add Credential" : "Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.isValid(hasSecret: !secret.isEmpty) || !draft.isChanged(hasSecret: !secret.isEmpty)
                              || running)
            }
            .padding(20)
        }
        // Wide enough for the "Sign in to AWS" picker: segments are all as wide as the longest title and never shrink, so
        // it needs 497 points plus the form's 60 of insets. A narrower sheet gets a form wider than itself.
        .frame(width: 580)
        // The AWS setup is longer than the screen allows for: the form scrolls inside a sheet of a fixed range.
        .frame(minHeight: draft.rolesAnywhereAvailable ? 480 : nil, idealHeight: draft.rolesAnywhereAvailable ? 680 : nil)
        .onChange(of: Self.hasSetup(queries)) { _, has in
            // Kept once known: a connection that drops while the person is in AWS changes nothing here.
            if has { draft.rolesAnywhereAvailable = true }
        }
        .serverConfirmation(add, title: "Add the credential?", confirmLabel: "Add")
        .serverConfirmation(update, title: "Save the credential?", confirmLabel: "Save")
        .interactiveDismissDisabled(running)
        .onDisappear { secret = "" }
    }

    private var footer: String {
        let endpoint = "Leave the endpoint empty for the S3 endpoint of the region."
        return switch (original == nil, draft.usesRolesAnywhere) {
        case (true, true): "The region is the bucket’s; leave it empty for us-east-1. \(endpoint)"
        case (true, false): "The node checks the key against the provider before saving it. An empty region means “auto” (Cloudflare R2)."
        case (false, true): "Changes apply in place: vaults that use this credential keep working with the new values. \(endpoint)"
        case (false, false): "Changes apply in place: vaults that use this credential keep working with the new values."
        }
    }

    /// The providers the daemon accepts, plus the current one when a newer daemon sent another.
    private var providers: [String] {
        let known = Provider.allCases.map(\.rawValue)
        return known.contains(draft.provider) || draft.provider.isEmpty ? known : known + [draft.provider]
    }

    /// Placeholders only, never saved.
    private var hint: (endpoint: String, region: String) {
        switch draft.provider {
        case Provider.aws.rawValue: ("https://s3.us-east-1.amazonaws.com", "us-east-1")
        case Provider.cloudflareR2.rawValue: ("https://<account-id>.r2.cloudflarestorage.com", "auto")
        case Provider.wasabi.rawValue: ("https://s3.us-east-1.wasabisys.com", "us-east-1")
        case Provider.backblazeB2.rawValue: ("https://s3.us-west-004.backblazeb2.com", "us-west-004")
        case Provider.digitalOcean.rawValue: ("https://nyc3.digitaloceanspaces.com", "nyc3")
        case Provider.minIO.rawValue: ("https://minio.example.com", "us-east-1")
        default: ("https://", "auto")
        }
    }

    private func save() async {
        // The secret leaves the form with this request; nothing keeps it afterwards.
        let typedSecret = secret
        secret = ""
        if let payload = draft.update(secret: typedSecret) {
            add.reset()
            if await update.run(payload) != nil { dismiss() }
        } else if let payload = draft.add(secret: typedSecret) {
            update.reset()
            if let answer = await add.run(payload) {
                onAdded?(answer.apiKey, draft.usesRolesAnywhere ? draft.trimmedBucket : "")
                dismiss()
            }
        }
    }
}
