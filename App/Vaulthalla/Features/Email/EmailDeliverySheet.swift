import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Sets up how a node sends email, or changes it: the provider, the sender, and how the server signs in to the provider.
/// Amazon SES is set up in AWS with the same steps as a storage credential (``AwsSetupFields``). A typed key is sent once
/// and forgotten; the server never sends one back. The rules are ``EmailDraft``'s.
struct EmailDeliverySheet: View {
    var node: Node

    private let queries: NodeQueries
    @State private var draft: EmailDraft
    @State private var key = EmailKey()
    @State private var saver = EmailSaver()
    @Environment(AppModel.self) private var model

    init(node: Node, settings: Ws.Email.Config.Get.Response, queries: NodeQueries) {
        self.node = node
        self.queries = queries
        _draft = State(initialValue: EmailDraft(settings, rolesAnywhereAvailable: queries.supports(command: .awsSetup) == .yes))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                provider
                sender
                if draft.asksFirstRecipient { firstRecipient }
                switch draft.provider {
                case .ses: ses
                case .resend: resend
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(saver.isRunning)

            VStack(alignment: .leading, spacing: 14) {
                EmailSaveFailure(failure: saver.failure)
                EmailSheetButtons(saver: saver, canSave: draft.isValid(key) && !draft.change(key).isEmpty) {
                    let saved = await saver.save(draft.change(key), on: node, model: model, queries: queries)
                    if saved { key = EmailKey() }
                    return saved
                }
            }
            .padding(20)
        }
        // As wide as the credential sheet: the sign-in picker needs it.
        .frame(width: 580)
        .frame(minHeight: 480, idealHeight: Self.idealHeight)
        .interactiveDismissDisabled(saver.isRunning)
        .onChange(of: queries.supports(command: .awsSetup) == .yes) { _, has in if has { draft.rolesAnywhereAvailable = true } }
        .onDisappear { key = EmailKey() }
        #if DEBUG
        .onAppear(perform: debugPrepare)
        #endif
    }

    #if DEBUG
    /// `-VHDebugEmailSheetHeight <points>` (DebugSnapshot) shows the whole form.
    private static let idealHeight = UserDefaults.standard.object(forKey: "VHDebugEmailSheetHeight") == nil
        ? 700 : UserDefaults.standard.double(forKey: "VHDebugEmailSheetHeight")
    #else
    private static let idealHeight: CGFloat = 700
    #endif

    // MARK: Fields

    private var provider: some View {
        Section {
            Toggle("Send email", isOn: $draft.enabled)
            Picker("Provider", selection: $draft.provider) {
                ForEach(EmailProvider.allCases) { Text($0.title).tag($0) }
            }
        } header: {
            Text(draft.isFirstSetup ? "Set up email for \(node.displayName)" : "Email from \(node.displayName)")
        }
    }

    private var sender: some View {
        Section {
            field("Sender's name", $draft.name, "Vaulthalla", draft.nameProblem)
            field("Sender's address", $draft.address, "ops@example.com", draft.address.isEmpty ? nil : draft.addressProblem)
            field("Replies go to", $draft.replyTo, "Optional", draft.replyToProblem)
            field("Web console", $draft.consoleURL, "https://vault.example.com", draft.consoleURLProblem)
        } footer: {
            Text("Emails link to the web console. Leave its address empty for emails without links.")
                .foregroundStyle(.fgSubtle)
        }
    }

    private var firstRecipient: some View {
        Section {
            field("Send notices to", $draft.firstRecipient, "you@example.com", draft.firstRecipientProblem)
        } footer: {
            Text("Alerts, the weekly recap and security notices. You can add people and choose what each gets afterwards.")
                .foregroundStyle(.fgSubtle)
        }
    }

    @ViewBuilder
    private var ses: some View {
        Section {
            field("Region", $draft.region, "us-east-1", draft.regionProblem)
        } header: {
            Text("Amazon SES")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("SES sends only from an address or domain you verified in this region. A new account starts in a sandbox, where it also sends only to verified addresses, until AWS lifts that on request.")
                    .foregroundStyle(.fgSubtle)
                if let url = EmailProviderLinks.identities(region: draft.region) {
                    Link("Verify an Address or Domain in Amazon SES", destination: url)
                }
            }
        }
        if draft.offersSignIn { AwsSignInSection(signIn: $draft.signIn) }
        if draft.usesRolesAnywhere {
            AwsSetupFields(arns: $draft.arns, request: draft.setup, missing: draft.setupMissing,
                           stored: draft.original.email.ses.rolesAnywhere?.wrapped,
                           hint: "AWS lets this sign-in send email and nothing else.", queries: queries) { EmptyView() }
        } else {
            Section {
                TextField("Access key ID", text: $key.accessKeyID, prompt: Text(draft.hasStoredKey ? "Unchanged" : "Required"))
                    .autocorrectionDisabled()
                SecureField("Secret access key", text: $key.secretAccessKey,
                            prompt: Text(draft.hasStoredKey ? "Unchanged" : "Required"))
            } header: {
                Text("Access key")
            } footer: {
                keyFooter
            }
        }
    }

    private var resend: some View {
        Section {
            SecureField("API key", text: $key.resend, prompt: Text(draft.hasStoredKey ? "Unchanged" : "Required"))
        } header: {
            Text("Resend")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                keyFooter
                HStack(spacing: 14) {
                    Link("Make an API Key in Resend", destination: EmailProviderLinks.resendKeys)
                    Link("Verify a Domain in Resend", destination: EmailProviderLinks.resendDomains)
                }
            }
        }
    }

    private var keyFooter: some View {
        Text(draft.hasStoredKey ? "The server holds a key. Type a new one only to replace it."
                                : "The key is sent to the server once and never shown again.")
            .foregroundStyle(.fgSubtle)
    }

    @ViewBuilder
    private func field(_ label: String, _ text: Binding<String>, _ prompt: String, _ problem: String?) -> some View {
        TextField(label, text: text, prompt: Text(prompt))
            .autocorrectionDisabled()
        if let problem {
            Text(problem)
                .font(.bodyText)
                .foregroundStyle(StatusTone.danger.color)
        }
    }

    #if DEBUG
    /// `-VHDebugEmailSheet setup|key|resend` fills the form in for a render (DebugSnapshot).
    private func debugPrepare() {
        guard let wanted = UserDefaults.standard.string(forKey: "VHDebugEmailSheet"), wanted != "delivery" else { return }
        if draft.isFirstSetup {
            draft.address = "vaulthalla@example.org"
            draft.consoleURL = "https://vault.example.org"
            draft.firstRecipient = "me@example.org"
        }
        switch wanted {
        case "key": draft.signIn = .accessKey
        case "resend": draft.provider = .resend
        default: break
        }
    }
    #endif
}
