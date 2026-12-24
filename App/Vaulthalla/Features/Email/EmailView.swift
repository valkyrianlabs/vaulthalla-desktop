import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// How a node sends email (`email.*`, super admins only): the provider and the sender, who gets alerts, recaps and
/// security notices, a test that says plainly whether it went out, and what was sent lately. The web console's
/// Notifications page is the reference; how often alerts repeat and when the recap comes is set there.
struct EmailView: View {
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.liveQueries(for: node) {
            EmailScreen(node: node, queries: queries)
                .environment(queries)
        } else {
            PlaceholderSection(node: node, section: .email)
        }
    }
}

private struct EmailScreen: View {
    var node: Node
    var queries: NodeQueries

    private enum Sheet: String, Identifiable {
        case delivery, recipients
        var id: Self { self }
    }

    @State private var sheet: Sheet?

    var body: some View {
        let config = queries.query(Ws.Email.Config.Get.self)
        NodePage(node: node, section: .email) {
            QueryContent(query: config, node: node, subject: "email settings") { settings in
                let status = EmailStatus(settings)
                let canChange = queries.supports(capability: .emailSettings) == .yes
                if !canChange { EmailConsoleNote(consoleURL: settings.email.baseURL) }
                EmailDeliveryPanel(settings: settings, status: status, onChange: canChange ? { sheet = .delivery } : nil)
                if status != .notSetUp {
                    EmailRecipientsPanel(config: settings.operatorEmails, onChange: canChange ? { sheet = .recipients } : nil)
                    EmailTestPanel(settings: settings, status: status, queries: queries)
                    EmailHistoryPanel(queries: queries)
                }
            }
        }
        .observing(config)
        .sheet(item: $sheet) { sheet in
            if let settings = config.value {
                switch sheet {
                case .delivery: EmailDeliverySheet(node: node, settings: settings, queries: queries)
                case .recipients: EmailRecipientsSheet(node: node, settings: settings, queries: queries)
                }
            }
        }
        #if DEBUG
        // `-VHDebugEmailSheet` (DebugSnapshot).
        .task(id: config.value == nil) {
            guard config.value != nil, let wanted = UserDefaults.standard.string(forKey: "VHDebugEmailSheet") else { return }
            sheet = wanted.hasPrefix("recipients") ? .recipients : .delivery
        }
        #endif
    }
}

// MARK: - Delivery

private struct EmailDeliveryPanel: View {
    var settings: Ws.Email.Config.Get.Response
    var status: EmailStatus
    /// Nil on a server that takes changes in its web console only.
    var onChange: (() -> Void)?

    var body: some View {
        if status == .notSetUp {
            Panel {
                EmptyState("This server doesn't send email yet", systemImage: "envelope",
                           message: "Connect Amazon SES or Resend. The server then sends alerts, a weekly recap and security notices, and the codes for share links that check an email address.") {
                    if let onChange {
                        Button("Set Up Email…", action: onChange)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        } else {
            Panel(title: "Delivery", subtitle: "Also carries the codes for share links that check an email address.") {
                VStack(alignment: .leading, spacing: 14) {
                    if case .needsKey(let provider) = status {
                        Callout(tone: .warn, systemImage: "key.slash") {
                            Text("The server has no key for \(provider.title), so nothing can be sent.")
                        }
                    }
                    DefinitionList(items: rows, termWidth: 130)
                }
            } actions: {
                HStack(spacing: 10) {
                    StatusBadge(label: status.label, tone: tone)
                    if let onChange { Button("Change…", action: onChange) }
                }
            }
        }
    }

    private var tone: StatusTone {
        switch status {
        case .on, .other(_, enabled: true): .ok
        case .needsKey: .warn
        case .notSetUp, .off, .other: .unknown
        }
    }

    private var rows: [(term: String, value: String)] {
        let email = settings.email
        var rows: [(term: String, value: String)] = []
        switch EmailProvider(rawValue: email.provider) {
        case .ses:
            rows.append(("Provider", "Amazon SES in \(email.ses.region)"))
            rows.append(("Signs in with", email.ses.auth == AwsSignIn.rolesAnywhere.rawValue ? "IAM Roles Anywhere" : "An access key"))
        case .resend: rows.append(("Provider", "Resend"))
        case nil: rows.append(("Provider", email.provider))
        }
        rows.append(("From", email.from))
        if let reply = email.replyTo { rows.append(("Replies go to", reply)) }
        rows.append(("Links open", email.baseURL ?? "No console address, so emails have no links"))
        return rows
    }
}

// MARK: - Recipients

private struct EmailRecipientsPanel: View {
    var config: WsModel.OperatorEmailsConfig
    var onChange: (() -> Void)?

    var body: some View {
        let list = EmailRecipients(config)
        Panel(title: "Who gets what") {
            VStack(alignment: .leading, spacing: 14) {
                if !list.enabled {
                    Callout(tone: .info, systemImage: "bell.slash") {
                        Text("Notices are switched off. Only the codes for share links are sent.")
                    }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 12) {
                    ForEach(EmailKind.allCases) { kind in
                        GridRow {
                            Text(kind.title).foregroundStyle(.fgSubtle).frame(width: 130, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                recipients(list, kind)
                                Text(kind.summary(config)).font(.caption).foregroundStyle(.fgSubtle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .font(.callout)
            }
        } actions: {
            if let onChange { Button("Change…", action: onChange) }
        }
    }

    @ViewBuilder
    private func recipients(_ list: EmailRecipients, _ kind: EmailKind) -> some View {
        let to = list.addresses(for: kind)
        if !list.sent.contains(kind) {
            Text("Switched off").foregroundStyle(.fgFaint)
        } else if to.isEmpty {
            Text("Nobody").foregroundStyle(StatusTone.warn.color)
        } else {
            Text(to.joined(separator: ", ")).foregroundStyle(.fg).textSelection(.enabled)
        }
    }
}

// MARK: - Test

private struct EmailTestPanel: View {
    var settings: Ws.Email.Config.Get.Response
    var status: EmailStatus

    @State private var to: String
    @State private var sentTo = ""
    @State private var test: NodeMutation<Ws.Email.Test.Send>

    init(settings: Ws.Email.Config.Get.Response, status: EmailStatus, queries: NodeQueries) {
        self.settings = settings
        self.status = status
        _to = State(initialValue: EmailRecipients(settings.operatorEmails).rows.first?.address ?? "")
        _test = State(initialValue: NodeMutation(Ws.Email.Test.Send.self, on: queries, invalidating: ["email.history"]))
    }

    private var canSend: Bool {
        switch status {
        case .on, .other(_, enabled: true): EmailAddress.isValid(to.trimmingCharacters(in: .whitespacesAndNewlines))
        default: false
        }
    }

    var body: some View {
        Panel(title: "Send a test", subtitle: "The server sends one email now and says what the provider answered.") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    TextField("To", text: $to, prompt: Text(verbatim: "you@example.com"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .autocorrectionDisabled()
                        .frame(maxWidth: 320)
                        .onSubmit { if canSend, !test.isRunning { send() } }
                    Button("Send Test Email", systemImage: "paperplane", action: send)
                        .disabled(!canSend || test.isRunning)
                    if test.isRunning { ProgressView().controlSize(.small) }
                }
                outcome
            }
        }
        #if DEBUG
        .task { if UserDefaults.standard.string(forKey: "VHDebugEmailTest") != nil { send() } }
        #endif
    }

    @ViewBuilder
    private var outcome: some View {
        switch test.phase {
        case .idle, .running: EmptyView()
        case .succeeded(let answer):
            Callout(tone: .ok, systemImage: "checkmark.circle") {
                Text("Sent to \(answer.to)").fontWeight(.semibold)
                Text("The provider took it. If it doesn't arrive in a few minutes, look in the spam folder.")
                    .foregroundStyle(.fgMuted)
            }
        case .failed(let error):
            let problem = EmailTestProblem(error, settings: settings.email, to: sentTo)
            Callout(tone: .danger, systemImage: "exclamationmark.triangle") {
                Text(problem.title).fontWeight(.semibold)
                if let advice = problem.advice { Text(advice).foregroundStyle(.fgMuted) }
                if !problem.links.isEmpty {
                    HStack(spacing: 14) {
                        ForEach(problem.links, id: \.self) { Link($0.title, destination: $0.url) }
                    }
                    .padding(.vertical, 2)
                }
                Text("The server's answer: \(problem.reason)")
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                    .textSelection(.enabled)
            }
        }
    }

    private func send() {
        let address = to.trimmingCharacters(in: .whitespacesAndNewlines)
        sentTo = address
        Task { await test.run(.init(to: address, dryRun: false)) }
    }
}

// MARK: - History

private struct EmailHistoryPanel: View {
    private let history: NodeQuery<Ws.Email.History>

    init(queries: NodeQueries) { history = queries.query(Ws.Email.History.self, .init(limit: 20)) }

    var body: some View {
        Panel(title: "Recent email", subtitle: "The last 20, with the ones that failed or were held back.") {
            switch history.state {
            case .idle, .loading: ProgressView().controlSize(.small)
            case .failed(let error): InlineProblem(error: error, subject: "recent email")
            case .loaded(let value, _):
                if value.history.isEmpty {
                    Text("Nothing was sent yet.").font(.callout).foregroundStyle(.fgSubtle)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(value.history, id: \.id) { EmailHistoryRow(record: $0) }
                    }
                }
            }
        }
        .observing(history, polling: .seconds(30))
    }
}

private struct EmailHistoryRow: View {
    var record: WsModel.EmailDeliveryRecord

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(Format.moment(iso: record.createdAt) ?? record.createdAt)
                .foregroundStyle(.fgSubtle)
                .monospacedDigit()
                .frame(width: 150, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.subject).foregroundStyle(.fg)
                if let reason = record.errorSummary, !reason.isEmpty {
                    Text(reason).font(.caption).foregroundStyle(.fgSubtle).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            StatusBadge(label: label, tone: tone)
        }
        .font(.callout)
    }

    private typealias Status = WsModel.EmailDeliveryRecord.Status

    private var label: String {
        switch record.status {
        case Status.sent: "Sent"
        case Status.failed: "Failed"
        case Status.suppressed: "Held back"
        case Status.dryRun: "Preview only"
        default: Format.words(record.status)
        }
    }

    private var tone: StatusTone {
        switch record.status {
        case Status.sent: .ok
        case Status.failed: .danger
        case Status.suppressed: .warn
        default: .unknown
        }
    }
}

#if DEBUG
#Preview("Email (preview data)") {
    let model = PreviewSamples.liveModel()
    EmailView(node: PreviewSamples.nodes[1])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1080, height: 980)
}
#endif
