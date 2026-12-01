import SwiftUI
import VHContract
import VHCore
import VHNodes

// MARK: - Create

/// Ask someone for a secret: a title, who asks, a message, the fields (from presets or by hand), whether they may add
/// fields or a note, and how long the link works. The form checks the node's limits as you type (`LockboxDraft`);
/// the coordinator makes this Mac's key and the lockbox, and the link comes back once.
struct CreateLockboxSheet: View {
    var node: Node
    var flows: LockboxCoordinator
    var onCreated: (IssuedLockbox, String) -> Void

    @State private var draft: LockboxDraft
    @State private var created: IssuedLockboxLink?
    @State private var running = false
    @State private var problem: LockboxProblem?
    @FocusState private var focusedField: UUID?
    @Environment(\.dismiss) private var dismiss

    init(node: Node, flows: LockboxCoordinator, draft: LockboxDraft,
         onCreated: @escaping (IssuedLockbox, String) -> Void) {
        self.node = node
        self.flows = flows
        self.onCreated = onCreated
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let created {
                done(created)
            } else {
                form
            }
        }
        .frame(width: 640)
        .interactiveDismissDisabled(running)
    }

    // MARK: Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("New Lockbox")
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 22)
            Form {
                Section("Request") {
                    TextField("Title", text: $draft.title, prompt: Text("What you're asking for"))
                    TextField("From", text: $draft.from, prompt: Text("Your name, as they'll see it"))
                    TextField("Message", text: $draft.message, prompt: Text("Optional: a line of context"), axis: .vertical)
                        .lineLimit(2...5)
                }

                Section {
                    presets
                    if draft.fields.isEmpty {
                        Text("Pick a preset above or add a field.")
                            .foregroundStyle(.fgSubtle)
                    }
                    ForEach($draft.fields) { $field in
                        LockboxFieldEditor(field: $field, position: position(of: field.id),
                                           problem: draft.problem(for: field.id), focus: $focusedField,
                                           canMoveUp: draft.canMove(field.id, by: -1),
                                           canMoveDown: draft.canMove(field.id, by: 1),
                                           onMove: { draft.move(field.id, by: $0) },
                                           onRemove: { draft.remove(field.id) })
                    }
                    Button("Add Field", systemImage: "plus") { focusedField = draft.addField() }
                        .disabled(draft.fields.count >= LockboxTemplate.maxFields)
                } header: {
                    Text("What they fill in")
                }

                Section {
                    Toggle("Let them add fields", isOn: $draft.allowExtra)
                    Toggle("Let them add a note", isOn: $draft.allowNote)
                    Picker("Link works for", selection: $draft.expiry) {
                        ForEach(LockboxExpiry.allCases) { expiry in
                            Text(expiry.title).tag(expiry)
                        }
                    }
                } header: {
                    Text("Options")
                } footer: {
                    Text("It opens only on this Mac. The key that unseals the answer is made here and never leaves it.")
                        .foregroundStyle(.fgSubtle)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 520)

            if let problem {
                Callout(tone: problem.tone.statusTone, systemImage: "exclamationmark.circle") {
                    Text(problem.title).fontWeight(.semibold)
                    Text(problem.detail)
                }
                .padding(.horizontal, 20)
            }

            HStack {
                if running { ProgressView().controlSize(.small) }
                if let first = draft.problems.first, !draft.title.isEmpty || !draft.fields.isEmpty {
                    Text(first.text)
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                        .lineLimit(2)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Lockbox") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.isReady || running)
            }
            .padding(20)
        }
    }

    private func position(of id: UUID) -> Int {
        (draft.fields.firstIndex { $0.id == id } ?? 0) + 1
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Presets")
                .font(.caption)
                .foregroundStyle(.fgSubtle)
            FlowLayout(spacing: 6) {
                ForEach(LockboxPreset.allCases, id: \.self) { preset in
                    Button(preset.title, systemImage: preset.systemImage) { draft.add(preset) }
                        .controlSize(.small)
                        .help("Add the fields for \(preset.title.lowercased())")
                        .accessibilityHint("Adds \(preset.fields.count) fields")
                }
            }
        }
    }

    // MARK: Done

    private func done(_ link: IssuedLockboxLink) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Lockbox created")
                .font(.title3.weight(.semibold))
            IssuedLockboxPanel(link: link, node: node)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
    }

    // MARK: Submit

    private func submit() async {
        guard draft.isReady, !running else { return }
        problem = nil
        running = true
        defer { running = false }
        do {
            let issued = try await flows.create(draft.builder(), expiresInSeconds: draft.expiresInSeconds)
            let from = draft.from.trimmingCharacters(in: .whitespacesAndNewlines)
            created = IssuedLockboxLink(issued, from: from)
            onCreated(issued, from)
        } catch {
            problem = LockboxCopy.problem(error)
        }
    }
}

/// One field in the create form: label, kind, hint, required, and its place in the list.
private struct LockboxFieldEditor: View {
    @Binding var field: LockboxDraft.Field
    var position: Int
    var problem: LockboxDraft.Problem?
    var focus: FocusState<UUID?>.Binding
    var canMoveUp: Bool
    var canMoveDown: Bool
    var onMove: (Int) -> Void
    var onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Label", text: $field.label, prompt: Text("Field \(position)"))
                    .focused(focus, equals: field.id)
                    .accessibilityLabel("Label of field \(position)")
                Picker("Kind", selection: $field.kind) {
                    ForEach(LockboxFieldKind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Kind of field \(position)")
                Toggle("Required", isOn: $field.required)
                    .toggleStyle(.checkbox)
                    .accessibilityLabel("Field \(position) is required")
                Button { onMove(-1) } label: { Image(systemName: "chevron.up") }
                    .disabled(!canMoveUp)
                    .accessibilityLabel("Move field \(position) up")
                    .help("Move up")
                Button { onMove(1) } label: { Image(systemName: "chevron.down") }
                    .disabled(!canMoveDown)
                    .accessibilityLabel("Move field \(position) down")
                    .help("Move down")
                Button(role: .destructive, action: onRemove) { Image(systemName: "minus.circle") }
                    .accessibilityLabel("Remove field \(position)")
                    .help("Remove this field")
            }
            .buttonStyle(.borderless)
            TextField("Hint", text: $field.hint, prompt: Text("Optional: a hint they'll see under the field"))
                .font(.callout)
                .accessibilityLabel("Hint for field \(position)")
            if let problem {
                Text(problem.text)
                    .font(.caption)
                    .foregroundStyle(StatusTone.warn.color)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - The issued link

/// The link the node just issued, shown once: copy it, or a short message ready to send. It opens only on this Mac.
struct IssuedLockboxPanel: View {
    var link: IssuedLockboxLink
    var node: Node
    var onDismiss: (() -> Void)?

    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.accentText)
                    .accessibilityHidden(true)
                Text(LockboxCopy.issuedHeadline(link.title))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let onDismiss {
                    Button("Dismiss", action: onDismiss)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                Text(link.text)
                    .font(.callout.monospaced())
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(link.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(.line)
                    }
                    .accessibilityLabel("Lockbox link")
                    .accessibilityValue(link.text)
                Button {
                    ShareClipboard.copy(link.text)
                    copied = LockboxCopy.copyLink
                } label: {
                    Label(copied == LockboxCopy.copyLink ? "Copied" : LockboxCopy.copyLink,
                          systemImage: copied == LockboxCopy.copyLink ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    ShareClipboard.copy(LockboxCopy.shareMessage(title: link.title, from: link.from, link: link.text,
                                                                 until: LockboxDate.moment(link.expires)))
                    copied = LockboxCopy.copyMessage
                } label: {
                    Label(copied == LockboxCopy.copyMessage ? "Copied" : LockboxCopy.copyMessage,
                          systemImage: copied == LockboxCopy.copyMessage ? "checkmark" : "text.bubble")
                }
                .help("Copy a short message with the link, ready to send")
            }
            // No `fixedSize` here: wrapping text that sizes itself above the table loops AppKit's constraint pass.
            Text(link.hasOrigin ? LockboxCopy.issuedOnce : "\(LockboxCopy.issuedOnce) \(LockboxCopy.issuedNoOrigin)")
                .font(.caption)
                .foregroundStyle(.fgSubtle)
        }
        .padding(12)
        .background(.accentSoft, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(.accentLine)
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.6))
            copied = nil
        }
    }
}

// MARK: - Open

/// Opens a sealed lockbox this Mac holds the key for: Touch ID (or the password) through the coordinator, then each
/// answer under its label, concealed until revealed, with copy (concealed, cleared after 90 seconds). The decrypted
/// values live only in this sheet's state and are dropped when it closes. "Save to 1Password…" stores them as a regular
/// 1Password item (`SaveToOnePasswordSheet`). It ends by deleting the answer from the server, or by closing and leaving
/// it there until its retention ends.
struct OpenLockboxSheet: View {
    var node: Node
    var row: LockboxRow
    var flows: LockboxCoordinator
    /// "Save to 1Password…": the account and helper Recovery Keys uses. When nil the sheet doesn't offer it.
    var onePassword: LockboxOnePasswordAccess?
    var onFinished: () -> Void

    private enum Phase {
        case opening
        case opened(OpenedLockbox, LockboxOpenedLayout)
        case failed(LockboxProblem)
    }

    @State private var phase = Phase.opening
    @State private var attempt = 0
    @State private var revealed: Set<String> = []
    @State private var copiedID: String?
    @State private var confirmingPurge = false
    @State private var finishing = false
    @State private var finishProblem: LockboxProblem?
    @State private var savingToOnePassword: OpenedLockboxBox?
    @State private var savedToOnePassword = false
    @Environment(\.dismiss) private var dismiss

    init(node: Node, row: LockboxRow, flows: LockboxCoordinator,
         onePassword: LockboxOnePasswordAccess? = nil, onFinished: @escaping () -> Void) {
        self.node = node
        self.row = row
        self.flows = flows
        self.onePassword = onePassword
        self.onFinished = onFinished
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                LockboxGlyph(row: row, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                    Text(node.displayName)
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                }
            }
            .accessibilityElement(children: .combine)

            switch phase {
            case .opening:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Opening with Touch ID or your Mac's password…")
                        .foregroundStyle(.fgSubtle)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            case .failed(let problem):
                Callout(tone: problem.tone.statusTone, systemImage: "lock.trianglebadge.exclamationmark") {
                    Text(problem.title).fontWeight(.semibold)
                    Text(problem.detail)
                }
            case .opened(let opened, let layout):
                answers(opened, layout)
            }

            if let finishProblem {
                Callout(tone: finishProblem.tone.statusTone, systemImage: "exclamationmark.circle") {
                    Text(finishProblem.title).fontWeight(.semibold)
                    Text(finishProblem.detail)
                }
            }

            footer
        }
        .padding(22)
        .frame(width: 560)
        .interactiveDismissDisabled(finishing)
        .task(id: attempt) { await open() }
        .onDisappear(perform: forget)
        .sheet(item: $savingToOnePassword) { box in
            if let onePassword {
                SaveToOnePasswordSheet(opened: box.opened, nodeName: node.displayName, access: onePassword) { next in
                    savedToOnePassword = true
                    if next == .deleteFromServer { Task { await purge() } }
                }
            }
        }
        .confirmationDialog(LockboxCopy.purgeTitle(row.title), isPresented: $confirmingPurge, titleVisibility: .visible) {
            Button(LockboxCopy.purgeConfirm, role: .destructive) { Task { await purge() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(LockboxCopy.purgeMessage(node: node.displayName))
        }
    }

    // MARK: Answers

    @ViewBuilder
    private func answers(_ opened: OpenedLockbox, _ layout: LockboxOpenedLayout) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !layout.missingRequired.isEmpty {
                    Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                        Text(LockboxCopy.missing(layout.missingRequired))
                    }
                }
                if layout.isEmpty {
                    Text(LockboxCopy.nothingAnswered)
                        .foregroundStyle(.fgSubtle)
                }
                ForEach(layout.answers) { item in value(item, in: opened) }
                if !layout.extras.isEmpty {
                    ShareInspectorSection("Added by them") {
                        ForEach(layout.extras) { item in value(item, in: opened) }
                    }
                    .padding(.top, 4)
                }
                if let note = layout.note {
                    value(note, in: opened)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 160, idealHeight: 320, maxHeight: 420)
    }

    private func value(_ item: LockboxOpenedItem, in opened: OpenedLockbox) -> some View {
        let shown = revealed.contains(item.id)
        return VStack(alignment: .leading, spacing: 4) {
            Text(item.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.fgSubtle)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Group {
                    if shown {
                        Text(opened.reveal(item))
                            .textSelection(.enabled)
                            .lineLimit(item.isMultiline ? 12 : 1)
                            .truncationMode(.middle)
                    } else {
                        Text(LockboxCopy.concealed)
                            .foregroundStyle(.fgSubtle)
                    }
                }
                .font(.body.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(shown ? "\(item.label): \(opened.reveal(item))" : "\(item.label), hidden")
                Button {
                    if shown { revealed.remove(item.id) } else { revealed.insert(item.id) }
                } label: {
                    Image(systemName: shown ? "eye.slash" : "eye")
                }
                .accessibilityLabel(shown ? "Hide \(item.label)" : "Show \(item.label)")
                .help(shown ? "Hide" : "Show")
                Button {
                    LockboxClipboard.shared.copy(opened.reveal(item))
                    copiedID = item.id
                } label: {
                    Image(systemName: copiedID == item.id ? "checkmark" : "doc.on.doc")
                }
                .accessibilityLabel("Copy \(item.label)")
                .help("Copy. The clipboard is cleared after 90 seconds.")
            }
            .buttonStyle(.borderless)
            if !item.hint.isEmpty {
                Text(item.hint)
                    .font(.caption)
                    .foregroundStyle(.fgFaint)
            }
        }
        .padding(10)
        .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
        .task(id: copiedID) {
            guard copiedID == item.id else { return }
            try? await Task.sleep(for: .seconds(1.6))
            if copiedID == item.id { copiedID = nil }
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        if case .opened(let opened, let layout) = phase {
            Text(LockboxCopy.keptUntil(row.deadline.date.map(LockboxDate.moment)))
                .font(.caption)
                .foregroundStyle(.fgSubtle)
            HStack {
                if finishing { ProgressView().controlSize(.small) }
                if onePassword != nil, !layout.isEmpty {
                    Button(LockboxCopy.saveToOnePassword) { savingToOnePassword = OpenedLockboxBox(opened: opened) }
                        .disabled(finishing)
                    if savedToOnePassword {
                        Label("Saved", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(StatusTone.ok.color)
                    }
                }
                Spacer()
                Button(LockboxCopy.closeWithoutDeleting) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(finishing)
                Button(LockboxCopy.purgeConfirm, role: .destructive) { confirmingPurge = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(finishing)
            }
        } else {
            HStack {
                Spacer()
                if case .failed = phase {
                    Button("Try Again") { attempt += 1 }
                }
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    // MARK: Actions

    private func open() async {
        phase = .opening
        do {
            let opened = try await flows.open(row.id, reason: LockboxCopy.openReason(row.title))
            phase = .opened(opened, LockboxOpenedLayout(opened))
        } catch {
            phase = .failed(LockboxCopy.problem(error))
        }
    }

    private func purge() async {
        finishProblem = nil
        finishing = true
        defer { finishing = false }
        do {
            try await flows.finish(row.id, .purge)
        } catch {
            finishProblem = LockboxCopy.problem(error)
            return
        }
        onFinished()
        dismiss()
    }

    /// Drops the decrypted values with the sheet.
    private func forget() {
        phase = .opening
        revealed = []
        copiedID = nil
        savingToOnePassword = nil
    }
}

/// An opened lockbox to present the save sheet for (`sheet(item:)` needs an identity; the answers have none to give).
private struct OpenedLockboxBox: Identifiable {
    let id = UUID()
    let opened: OpenedLockbox
}
