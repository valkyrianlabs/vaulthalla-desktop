import AppKit
import SwiftUI
import VHContract
import VHNodes

/// Signing in to AWS with IAM Roles Anywhere, as form sections: the setup in AWS (`aws.setup`: a console link with
/// everything filled in, or the same as AWS CLI commands), the setup code AWS shows afterwards, and the three ARNs it
/// holds. The node runs nothing in AWS. A storage credential and SES email sign in the same way and share this; `target`
/// holds what the setup is for, such as a credential's bucket.
struct AwsSetupFields<Target: View>: View {
    @Binding var arns: RolesAnywhereArns
    var request: Ws.Aws.Setup.Payload
    /// What the setup still needs, in words; nil when it can be asked for.
    var missing: String?
    /// The new credential's name, which the certificate AWS trusts is issued for; nil where it can't change.
    var name: String?
    var stored: WsModel.RolesAnywhere?
    var hint: String
    private let target: Target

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

    init(arns: Binding<RolesAnywhereArns>, request: Ws.Aws.Setup.Payload, missing: String?, name: String? = nil,
         stored: WsModel.RolesAnywhere?, hint: String, queries: NodeQueries, @ViewBuilder target: () -> Target) {
        _arns = arns
        self.request = request
        self.missing = missing
        self.name = name
        self.stored = stored
        self.hint = hint
        self.target = target()
        _setup = State(initialValue: NodeMutation(Ws.Aws.Setup.self, on: queries))
        _showsArns = State(initialValue: stored != nil)
    }

    var body: some View {
        setupSection
        codeSection
    }

    // MARK: Setup in AWS

    private var setupSection: some View {
        Section {
            target
            HStack {
                Button("Set Up in AWS", systemImage: "arrow.up.forward.square") { Task { await start() } }
                    .disabled(missing != nil || setup.isRunning)
                if setup.isRunning { ProgressView().controlSize(.small) }
                if let missing {
                    Text(missing).font(.secondaryText).foregroundStyle(.fgSubtle)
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
            if let asked = answer?.name, asked != name {
                Text(AwsSignInCopy.renamed(from: asked)).foregroundStyle(StatusTone.warn.color)
            } else {
                Text(hint).foregroundStyle(.fgSubtle)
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
        .font(.secondaryText)
        .foregroundStyle(.fgMuted)
    }

    private func commands(_ text: String) -> some View {
        DisclosureGroup("Use the AWS CLI instead", isExpanded: $showsCommands) {
            AwsTextBlock(text: text, hint: AwsSignInCopy.commandsHint)
                .padding(.top, 6)
        }
    }

    private func start() async {
        let name = name
        guard let response = await setup.run(request) else { return }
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
                    if let found = RolesAnywhereArns(setupCode: text) { arns = found }
                }
            DisclosureGroup("The three ARNs", isExpanded: $showsArns) {
                arn("Trust anchor ARN", $arns.trustAnchor, arns.trustAnchorProblem)
                arn("Profile ARN", $arns.profile, arns.profileProblem)
                arn("Role ARN", $arns.role, arns.roleProblem)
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
                .font(.bodyText)
                .foregroundStyle(StatusTone.danger.color)
        }
    }

    private var certificateFile: String? {
        guard let stored, stored.certificateSource == WsModel.RolesAnywhere.CertificateSource.files else { return nil }
        return stored.certificatePath?.wrapped
    }
}

/// IAM Roles Anywhere, or an access key and what is wrong with one.
struct AwsSignInSection: View {
    @Binding var signIn: AwsSignIn

    var body: some View {
        Section {
            Picker("How to sign in to AWS", selection: $signIn) {
                ForEach(AwsSignIn.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        } header: {
            Text("Sign in to AWS")
        } footer: {
            switch signIn {
            case .rolesAnywhere: Text(AwsSignInCopy.explanation).foregroundStyle(.fgSubtle)
            case .accessKey: Text(AwsSignInCopy.accessKeyWarning).foregroundStyle(StatusTone.warn.color)
            }
        }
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
                    .font(.secondaryCode)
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
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
