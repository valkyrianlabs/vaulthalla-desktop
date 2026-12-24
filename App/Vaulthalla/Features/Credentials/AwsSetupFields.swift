import AppKit
import SwiftUI
import VHContract
import VHNodes

/// Signing in to AWS with IAM Roles Anywhere, as form sections: the setup in AWS (`aws.setup`: a console link with
/// everything filled in, or the same as AWS CLI commands), the setup code AWS shows afterwards, and the three ARNs it
/// holds. The node runs nothing in AWS.
struct AwsSetupFields: View {
    @Binding var draft: CredentialDraft

    @State private var setup: NodeMutation<Ws.Aws.Setup>
    @State private var answer: Answer?
    @State private var code = ""
    @State private var showsCommands = false
    @State private var showsArns: Bool

    /// What the node answered, and the new credential's name it was asked for.
    private struct Answer {
        var response: Ws.Aws.Setup.Response
        var name: String?

        var console: URL? { response.consoleURL.flatMap(AwsConsoleLink.url) }
    }

    init(draft: Binding<CredentialDraft>, queries: NodeQueries) {
        _draft = draft
        _setup = State(initialValue: NodeMutation(Ws.Aws.Setup.self, on: queries))
        _showsArns = State(initialValue: draft.wrappedValue.original?.signIn == .rolesAnywhere)
    }

    var body: some View {
        setupSection
        codeSection
    }

    // MARK: Setup in AWS

    private var setupSection: some View {
        Section {
            TextField("Bucket", text: $draft.bucket, prompt: Text(draft.original == nil ? "bucket-name" : "Optional"))
                .autocorrectionDisabled()
            Toggle("Create this bucket in AWS", isOn: $draft.createBucket)
                .disabled(draft.trimmedBucket.isEmpty)
            HStack {
                Button("Set Up in AWS", systemImage: "arrow.up.forward.square") { Task { await start() } }
                    .disabled(draft.setupMissing != nil || setup.isRunning)
                if setup.isRunning { ProgressView().controlSize(.small) }
                if let missing = draft.setupMissing {
                    Text(missing).font(.callout).foregroundStyle(.fgSubtle)
                }
            }
            MutationError(error: setup.error)
            if let answer {
                if let console = answer.console {
                    steps(console)
                } else {
                    Text(answer.response.consoleURL == nil ? AwsSignInCopy.noConsole(answer.response.region)
                                                           : AwsSignInCopy.badLink)
                        .foregroundStyle(.fgMuted)
                }
                commands(answer.response.commands)
            }
        } header: {
            Text("Set up in AWS")
        } footer: {
            if let name = answer?.name, name != draft.trimmedName {
                Text(AwsSignInCopy.renamed(from: name)).foregroundStyle(StatusTone.warn.color)
            } else {
                Text(AwsSignInCopy.bucketHint).foregroundStyle(.fgSubtle)
            }
        }
    }

    private func steps(_ console: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(AwsSignInCopy.steps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). \(step)")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Open AWS Again") { NSWorkspace.shared.open(console) }
                .buttonStyle(.link)
        }
        .font(.callout)
        .foregroundStyle(.fgMuted)
    }

    private func commands(_ text: String) -> some View {
        DisclosureGroup("Use the AWS CLI instead", isExpanded: $showsCommands) {
            AwsTextBlock(text: text, hint: AwsSignInCopy.commandsHint)
                .padding(.top, 6)
        }
    }

    private func start() async {
        let name = draft.original == nil ? draft.trimmedName : nil
        guard let response = await setup.run(draft.setup) else { return }
        let answer = Answer(response: response, name: name)
        self.answer = answer
        showsCommands = answer.console == nil
        if let console = answer.console { NSWorkspace.shared.open(console) }
    }

    // MARK: Setup code and ARNs

    private var codeProblem: String? {
        code.allSatisfy(\.isWhitespace) || RolesAnywhereArns(setupCode: code) != nil ? nil : AwsSignInCopy.codeProblem
    }

    private var codeSection: some View {
        Section {
            TextField("Setup code", text: $code, prompt: Text("arn:aws:rolesanywhere:…"))
                .autocorrectionDisabled()
                .onChange(of: code) { _, text in
                    if let arns = RolesAnywhereArns(setupCode: text) { draft.arns = arns }
                }
            DisclosureGroup("The three ARNs", isExpanded: $showsArns) {
                arn("Trust anchor ARN", $draft.arns.trustAnchor, draft.arns.trustAnchorProblem)
                arn("Profile ARN", $draft.arns.profile, draft.arns.profileProblem)
                arn("Role ARN", $draft.arns.role, draft.arns.roleProblem)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(codeProblem ?? AwsSignInCopy.codeHint)
                    .foregroundStyle(codeProblem == nil ? Color.fgSubtle : StatusTone.danger.color)
                if let path = certificateFile {
                    Text("Signs in with the certificate file \(path) on the server. Change it with vh there.")
                        .foregroundStyle(.fgSubtle)
                }
            }
        }
    }

    @ViewBuilder
    private func arn(_ label: String, _ text: Binding<String>, _ problem: String?) -> some View {
        TextField(label, text: text)
            .autocorrectionDisabled()
        if let problem, !text.wrappedValue.allSatisfy(\.isWhitespace) {
            Text(problem)
                .font(.callout)
                .foregroundStyle(StatusTone.danger.color)
        }
    }

    private var certificateFile: String? {
        guard let stored = draft.original?.rolesAnywhere,
              stored.certificateSource == WsModel.RolesAnywhere.CertificateSource.files else { return nil }
        return stored.certificatePath?.wrapped
    }
}

/// Commands or a policy to take to AWS: selectable, scrolling both ways, with **Copy**.
struct AwsTextBlock: View {
    var text: String
    var hint: String?
    var height: CGFloat = 180

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView([.horizontal, .vertical]) {
                Text(text)
                    .font(.caption.monospaced())
                    .foregroundStyle(.fg)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: height)
            .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
            HStack {
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                if let hint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
