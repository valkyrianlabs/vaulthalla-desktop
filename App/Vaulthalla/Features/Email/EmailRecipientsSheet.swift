import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Who gets alerts, the weekly recap and security notices, and which of them are sent at all.
struct EmailRecipientsSheet: View {
    var node: Node

    private let queries: NodeQueries
    private let settings: Ws.Email.Config.Get.Response
    @State private var list: EmailRecipients
    @State private var adding = ""
    @State private var problem: String?
    @State private var saver = EmailSaver()
    @Environment(AppModel.self) private var model

    init(node: Node, settings: Ws.Email.Config.Get.Response, queries: NodeQueries) {
        self.node = node
        self.queries = queries
        self.settings = settings
        _list = State(initialValue: EmailRecipients(settings.operatorEmails))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    Toggle("Send notices", isOn: $list.enabled)
                    if list.enabled {
                        ForEach(EmailKind.allCases) { kind in
                            Toggle(isOn: sends(kind)) {
                                Text(kind.title)
                                Text(kind.summary(settings.operatorEmails))
                            }
                        }
                    }
                } header: {
                    Text("Notices from \(node.displayName)")
                }
                if list.enabled { people }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(saver.isRunning)

            VStack(alignment: .leading, spacing: 14) {
                EmailSaveFailure(failure: saver.failure)
                EmailSheetButtons(saver: saver, canSave: list.patch != nil) {
                    await saver.save(.init(settings: .init(operatorEmails: list.patch)), on: node, model: model, queries: queries)
                }
            }
            .padding(20)
        }
        .frame(width: 580)
        .frame(minHeight: 420, idealHeight: 560)
        .interactiveDismissDisabled(saver.isRunning)
    }

    private var people: some View {
        Section {
            ForEach(list.rows) { row in
                HStack(spacing: 14) {
                    Text(row.address)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(EmailKind.allCases) { kind in
                        Toggle(kind.title, isOn: gets(kind, row))
                            .toggleStyle(.checkbox)
                            .disabled(!list.sent.contains(kind))
                    }
                    Button("Remove \(row.address)", systemImage: "minus.circle") { list.remove(row.address) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            HStack {
                TextField("Add an address", text: $adding, prompt: Text(verbatim: "you@example.com"))
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(adding.allSatisfy(\.isWhitespace))
            }
            if let problem { Text(problem).font(.bodyText).foregroundStyle(StatusTone.danger.color) }
        } header: {
            Text("Who gets them")
        } footer: {
            if list.rows.contains(where: \.kinds.isEmpty) {
                Text("An address that gets nothing is taken off the list when you save.").foregroundStyle(.fgSubtle)
            }
        }
        .onChange(of: adding) { problem = nil }
    }

    private func sends(_ kind: EmailKind) -> Binding<Bool> {
        Binding(get: { list.sent.contains(kind) }, set: { if $0 { list.sent.insert(kind) } else { list.sent.remove(kind) } })
    }

    private func gets(_ kind: EmailKind, _ row: EmailRecipients.Row) -> Binding<Bool> {
        Binding(get: { row.kinds.contains(kind) }, set: { list.set(kind, $0, for: row.address) })
    }

    private func add() {
        problem = list.add(adding)
        if problem == nil { adding = "" }
    }
}
