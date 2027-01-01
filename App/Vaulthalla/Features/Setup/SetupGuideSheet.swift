import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The setup guide of one server, one question at a time (`setup.guide.*`). The server keeps the list, the answers and
/// the place somebody stopped at, so it goes on in the web console and the other way round. Each answer is saved on
/// Continue; nothing waits for the end.
struct SetupGuideSheet: View {
    var node: Node
    var queries: NodeQueries

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var guide: WsModel.SetupGuide?
    @State private var place = SetupGuidePlace.summary
    @State private var loadError: WsError?
    @State private var failure: SetupGuideFailure?
    @State private var isBusy = false
    @State private var confirmsRecommended = false

    var body: some View {
        Group {
            if let guide {
                HStack(spacing: 0) {
                    steps(guide)
                    Divider()
                    page(guide)
                }
            } else {
                waiting
            }
        }
        .sheetFrame(width: 820, height: 580)
        .task { await load() }
        .interactiveDismissDisabled(isBusy)
        .confirmationDialog("Use the recommended settings?", isPresented: $confirmsRecommended) {
            Button("Use Recommended") { Task { await useRecommended() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("For every question nobody has answered yet. Protections that are on stay on, and no vault is created.")
        }
    }

    // MARK: Parts

    private var waiting: some View {
        VStack(spacing: 14) {
            if let loadError {
                InlineProblem(error: loadError, subject: "the setup guide")
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            } else {
                ProgressView()
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func steps(_ guide: WsModel.SetupGuide) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Set up \(node.displayName)")
                .font(.bodyText.weight(.semibold))
                .foregroundStyle(.fg)
                .padding(.horizontal, 8)
            Text(guide.position(of: place).map { "Question \($0) of \(guide.total)" } ?? "\(guide.answered) of \(guide.total) answered")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            ForEach(Array(guide.steps.enumerated()), id: \.element.id) { index, step in
                let isCurrent = guide.step(of: place)?.id == step.id
                Button {
                    if let first = step.questions.first(where: { !$0.answered }) ?? step.questions.first { go(to: .question(first.id)) }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: step.isAnswered ? "checkmark.circle" : "\(index + 1).circle")
                            .font(.system(size: 15))
                            .foregroundStyle(step.isAnswered || isCurrent ? .accentText : .fgSubtle)
                        Text(step.title)
                            .fontWeight(isCurrent ? .semibold : .regular)
                            .foregroundStyle(.fg)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .background(isCurrent ? Color.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusControl))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(step.title)\(step.isAnswered ? ", answered" : "")")
            }
            Spacer(minLength: 0)
        }
        .disabled(isBusy)
        .padding(12)
        .padding(.top, 10)
        .frame(width: 216)
        .background(.surface1)
    }

    @ViewBuilder
    private func page(_ guide: WsModel.SetupGuide) -> some View {
        if case .question(let id) = place, let question = guide.question(id) {
            SetupGuideQuestionPage(question: question, facts: guide.step(of: place)?.facts ?? [], node: node,
                                   failure: failure, isBusy: isBusy, goesBack: guide.place(before: place) != nil,
                                   canUseRecommended: guide.canUseRecommended) { action in
                handle(action, question: question)
            }
            .id(id)
        } else {
            SetupGuideSummary(guide: guide, node: node, onQuestion: { go(to: .question($0)) },
                              onRecoveryKeys: { leave(to: .recoveryKeys) }, onDone: { Task { await finish() } })
        }
    }

    // MARK: Doing

    private func handle(_ action: SetupGuideQuestionPage.Action, question: WsModel.SetupGuideQuestion) {
        guard let guide else { return }
        switch action {
        case .back: if let before = guide.place(before: place) { go(to: before) }
        case .later: Task { await later() }
        case .recommended: confirmsRecommended = true
        case .addBucket: leave(to: .vaults)
        case .openRecoveryKeys: leave(to: .recoveryKeys)
        case .next(let answer): Task { await save(answer, of: question) }
        }
    }

    private func go(to next: SetupGuidePlace) {
        failure = nil
        place = next
    }

    /// Closes the guide for a page of the app; its place is kept.
    private func leave(to section: NodeSection) {
        dismiss()
        model.selectNode(node.id, section: section)
        Task { await mark(.later) }
    }

    private func load() async {
        guard guide == nil else { return }
        switch await queries.perform(Ws.Setup.Guide.Get.self, .init()) {
        case .success(let answer):
            guide = answer.guide
            place = answer.guide.start
            #if DEBUG
            // `-VHDebugSetupGuide <question id>|summary` opens there (DebugSnapshot).
            if let wanted = UserDefaults.standard.string(forKey: "VHDebugSetupGuide") {
                place = answer.guide.question(wanted) == nil ? .summary : .question(wanted)
            }
            #endif
            // Seen now: it doesn't open by itself again, here or in the web console.
            if answer.guide.status != WsModel.SetupGuide.Status.finished { await mark(.started) }
        case .failure(let error): loadError = error
        case .needsConfirmation(let request): loadError = .error(request.message)
        }
    }

    private func save(_ answer: SetupGuideQuestionPage.Answer, of question: WsModel.SetupGuideQuestion) async {
        guard let current = guide, !isBusy else { return }
        let next = current.place(after: place)
        guard question.needsSaving(choice: answer.choice, value: answer.amount) else { return go(to: next) }
        await run {
            if let name = answer.vaultName {
                _ = try await $0.send(Ws.Storage.Vault.Add.self, payload: .init(name: name, type: .local))
            }
            // Opening the device port asks for this Mac's approval key; everything else is saved on its session.
            return try await DeviceApproval.send(
                Ws.Setup.Guide.Answer.self,
                payload: .init(question: question.id, choice: answer.choice, value: answer.amount.map { .value($0) }),
                signer: try? model.approvals?.signer(for: node.id), context: ApprovalKeys.context(for: node), via: $0).guide
        } then: {
            go(to: next)
        }
        if answer.vaultName != nil { queries.invalidate(prefix: "storage.vault") }
    }

    private func useRecommended() async {
        await run {
            try await $0.send(Ws.Setup.Guide.Recommended.self, payload: .init()).guide
        } then: {
            go(to: .summary)
        }
    }

    private func run(_ work: (any NodeTransport) async throws -> WsModel.SetupGuide, then done: () -> Void) async {
        isBusy = true
        failure = nil
        defer { isBusy = false }
        do {
            guard let transport = model.transport(for: node.id) else { throw WsError.disconnected }
            guide = try await work(transport)
            queries.invalidate(prefix: "setup.guide")
            done()
        } catch {
            failure = SetupGuideFailure(error)
        }
    }

    private func later() async {
        await mark(.later)
        dismiss()
    }

    private func finish() async {
        if let guide, guide.answered == guide.total { await mark(.finished) } else { await mark(.later) }
        dismiss()
        model.selectNode(node.id, section: .files)
    }

    /// Where it was left. Only a convenience: a server that can't keep it stops nobody.
    private func mark(_ status: Ws.Setup.Guide.Update.Payload.Status) async {
        var question: Nullable<String>?
        if case .question(let id) = place { question = .value(id) }
        _ = await queries.perform(Ws.Setup.Guide.Update.self, .init(status: status, question: question),
                                  invalidating: ["setup.guide.state"])
    }
}
