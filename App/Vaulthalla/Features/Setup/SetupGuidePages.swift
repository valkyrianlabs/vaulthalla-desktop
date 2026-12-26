import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// One question, as the server describes it: the choices, what people don't expect, when it applies and its name in
/// config.yaml.
struct SetupGuideQuestionPage: View {
    struct Answer {
        var choice: String
        /// The amount of the cost warning; nil for every other answer.
        var amount: String?
        /// Set when the answer creates the first vault.
        var vaultName: String?
    }

    enum Action {
        case back, later, recommended, addBucket, openRecoveryKeys
        case next(Answer)
    }

    var question: WsModel.SetupGuideQuestion
    var facts: [WsModel.SetupGuideFact]
    var node: Node
    var failure: SetupGuideFailure?
    var isBusy: Bool
    var goesBack: Bool
    var canUseRecommended: Bool
    var onAction: (Action) -> Void

    @State private var choice: String?
    @State private var amount: String
    @State private var vaultName = "My files"
    @FocusState private var amountIsFocused: Bool

    init(question: WsModel.SetupGuideQuestion, facts: [WsModel.SetupGuideFact], node: Node, failure: SetupGuideFailure?,
         isBusy: Bool, goesBack: Bool, canUseRecommended: Bool, onAction: @escaping (Action) -> Void) {
        self.question = question
        self.facts = facts
        self.node = node
        self.failure = failure
        self.isBusy = isBusy
        self.goesBack = goesBack
        self.canUseRecommended = canUseRecommended
        self.onAction = onAction
        _choice = State(initialValue: question.initialChoice)
        _amount = State(initialValue: question.value ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(question.title)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.fg)
                        Text(question.text)
                            .foregroundStyle(.fgMuted)
                    }
                    if let only = question.nothingToChoose {
                        Text(only).foregroundStyle(.fg)
                    } else {
                        choices
                    }
                    extras
                    Text("\(Text("Keep in mind:").fontWeight(.semibold).foregroundStyle(.fg)) \(question.keepInMind)")
                        .foregroundStyle(.fgMuted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2))
                    SetupGuideFailureView(failure: failure, node: node)
                    applies
                    if !facts.isEmpty { SetupGuideFacts(facts: facts) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            buttons
        }
        .disabled(isBusy)
    }

    // MARK: Parts

    private var choices: some View {
        Picker(question.title, selection: $choice) {
            ForEach(question.choices, id: \.id) { choice in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(choice.title)
                            .foregroundStyle(.fg)
                        if choice.id == question.current { tag("Set now") }
                        if choice.id == question.recommended { tag("Recommended") }
                    }
                    Text(question.isAvailable(choice) ? choice.text : choice.unavailable)
                        .font(.callout)
                        .foregroundStyle(.fgSubtle)
                }
                .padding(.vertical, 5)
                .tag(String?.some(choice.id))
                .selectionDisabled(!question.isAvailable(choice))
            }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
    }

    private func tag(_ words: String) -> some View {
        Text(words)
            .font(.caption)
            .foregroundStyle(.accentText)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(.accentSoft, in: Capsule())
    }

    @ViewBuilder
    private var extras: some View {
        if question.current.isEmpty, !question.answer.isEmpty, question.nothingToChoose == nil,
           question.id != SetupGuideQuestionID.keys, !question.asksVaultName(choice) {
            Text("Set now: \(question.answer)")
                .foregroundStyle(.fgMuted)
        }
        if question.asksAmount(choice) {
            LabeledContent("Dollars a month") {
                TextField("Dollars a month", text: $amount)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($amountIsFocused)
                    .frame(width: 90)
                if !amount.isEmpty, !isAmount {
                    Text("Enter an amount such as 10 or 12.50.")
                        .font(.caption)
                        .foregroundStyle(StatusTone.danger.color)
                }
            }
            .fixedSize()
        }
        if question.asksVaultName(choice) {
            LabeledContent("Name") {
                TextField("Name", text: $vaultName)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            .fixedSize()
        }
        if question.id == SetupGuideQuestionID.keys { keysHelp }
    }

    @ViewBuilder
    private var keysHelp: some View {
        switch choice {
        case "desktop":
            Button("Open Recovery Keys") { onAction(.openRecoveryKeys) }
        case "command":
            VStack(alignment: .leading, spacing: 8) {
                Text("On the server, with your own GPG key. Then move both files off that machine.")
                    .foregroundStyle(.fgMuted)
                CommandSnippet(command: "vh vault keys export all --recipient <your GPG key> --output vault-keys.json.gpg")
                CommandSnippet(command: "vh secret export all --recipient <your GPG key> --output server-secrets.json.gpg")
            }
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var applies: some View {
        if !question.applies.isEmpty || !question.keys.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                if !question.applies.isEmpty { Text(question.applies) }
                ForEach(question.keys, id: \.self) { Text($0).fontDesign(.monospaced).textSelection(.enabled) }
            }
            .font(.caption)
            .foregroundStyle(.fgSubtle)
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if canUseRecommended {
                Button("Use Recommended…") { onAction(.recommended) }
                    .help("For every question nobody has answered yet")
            }
            Spacer()
            if isBusy { ProgressView().controlSize(.small) }
            Button("Later") { onAction(.later) }
                .keyboardShortcut(.cancelAction)
                .help("Your answers are kept, and so is your place")
            if goesBack { Button("Back") { onAction(.back) } }
            Button(continueLabel) { proceed() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canContinue)
        }
        .controlSize(.large)
        .padding(14)
    }

    // MARK: The answer

    private var isAmount: Bool { WsModel.SetupGuideQuestion.isAmount(amount) }

    private var name: String { vaultName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canContinue: Bool {
        guard question.nothingToChoose == nil else { return true }
        // Answered without a choice: a value the guide doesn't offer, which stays.
        guard choice != nil else { return question.answered }
        return (!question.asksAmount(choice) || isAmount) && (!question.asksVaultName(choice) || !name.isEmpty)
    }

    private var continueLabel: String {
        if question.addsBucket(choice) { return "Open Vaults" }
        return question.asksVaultName(choice) ? "Create Vault" : "Continue"
    }

    private func proceed() {
        if question.addsBucket(choice) { return onAction(.addBucket) }
        onAction(.next(Answer(choice: choice ?? "", amount: question.asksAmount(choice) ? amount : nil,
                              vaultName: question.asksVaultName(choice) ? name : nil)))
    }
}

/// Why the answer wasn't saved, and what to do about it.
private struct SetupGuideFailureView: View {
    var failure: SetupGuideFailure?
    var node: Node

    var body: some View {
        switch failure {
        case nil: EmptyView()
        case .cancelled:
            Callout(tone: .info, systemImage: "touchid") { Text("Not approved, so nothing was changed.") }
        case .consoleOnly:
            Callout(tone: .warn, systemImage: "lock") {
                Text("Change this one in the web console").fontWeight(.semibold)
                Text("\(node.displayName) asks for a confirmation that a paired Mac can't give. Nothing was changed.")
                    .foregroundStyle(.fgMuted)
            }
        case .needsApprovalKey:
            Callout(tone: .warn, systemImage: "touchid") {
                Text("This Mac can't approve it yet").fontWeight(.semibold)
                Text("\(node.displayName) asks for an approval here, and nothing was changed. Set up approvals on this Mac, or do this in the web console.")
                    .foregroundStyle(.fgMuted)
                ApprovalKeySetupOffer(node: node)
                    .padding(.top, 4)
            }
        case .refused(let error):
            MutationError(error: error)
        }
    }
}

struct SetupGuideFacts: View {
    var facts: [WsModel.SetupGuideFact]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Good to know")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.fg)
            ForEach(facts, id: \.text) { fact in
                VStack(alignment: .leading, spacing: 2) {
                    Text(fact.text)
                        .font(.callout)
                        .foregroundStyle(.fgMuted)
                    ForEach(fact.keys, id: \.self) {
                        Text($0)
                            .font(.caption.monospaced())
                            .foregroundStyle(.fgSubtle)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

/// The last page: what is still to do, and everything that is set.
struct SetupGuideSummary: View {
    var guide: WsModel.SetupGuide
    var node: Node
    var onQuestion: (String) -> Void
    var onRecoveryKeys: () -> Void
    var onDone: () -> Void

    @State private var showsFacts = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(guide.answered == guide.total ? "\(node.displayName) is set up" : "What is set so far")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.fg)
                        Text("You can change all of this later. The guide stays on the Overview.")
                            .foregroundStyle(.fgMuted)
                    }
                    if !guide.open.isEmpty { stillOpen }
                    VStack(spacing: 0) {
                        ForEach(guide.questions, id: \.id) { question in
                            row(question)
                            Divider()
                        }
                    }
                    DisclosureGroup("Good to know: \(guide.facts.count) more things this server does", isExpanded: $showsFacts) {
                        SetupGuideFacts(facts: guide.facts)
                            .padding(.top, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(.fgMuted)
                }
                .padding(24)
            }
            Divider()
            HStack {
                Spacer()
                Button("Open Files", action: onDone)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(14)
        }
    }

    private var stillOpen: some View {
        Callout(tone: .warn, systemImage: "checklist") {
            Text("Still open").fontWeight(.semibold)
            ForEach(guide.open, id: \.id) { item in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title).foregroundStyle(.fg)
                        Text(item.text).foregroundStyle(.fgMuted)
                    }
                    Spacer(minLength: 12)
                    if item.id == SetupGuideQuestionID.keys {
                        Button("Back Up…", action: onRecoveryKeys)
                    } else if guide.question(item.id) != nil {
                        Button("Answer") { onQuestion(item.id) }
                    }
                }
                .padding(.top, 5)
            }
        }
    }

    private func row(_ question: WsModel.SetupGuideQuestion) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(question.name)
                .foregroundStyle(.fgMuted)
            Spacer(minLength: 12)
            Text(question.answer)
                .foregroundStyle(.fg)
                .multilineTextAlignment(.trailing)
            Button(question.answered ? "Change" : "Answer") { onQuestion(question.id) }
                .buttonStyle(.link)
                .accessibilityLabel("\(question.answered ? "Change" : "Answer"): \(question.name)")
        }
        .padding(.vertical, 7)
    }
}
