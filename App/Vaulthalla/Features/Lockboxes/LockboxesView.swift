import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The node's lockboxes (`lockbox.list`, the server's design/core/lockbox.md): one-time links that ask someone for a
/// secret, sealed in their browser to a key only this Mac holds. A sortable table with an inspector; lockboxes are
/// created, opened, revoked and removed here. The link is shown once, when the lockbox is created. Rows follow the
/// node's `lockbox.changed` pushes (AppModel invalidates the list), and this Mac's keys of finished lockboxes are
/// dropped when the section loads (`LockboxCoordinator.reconcile()`).
struct LockboxesView: View {
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.liveQueries(for: node), let flows = model.lockboxCoordinator(for: node.id) {
            LockboxesScreen(node: node, queries: queries, flows: flows)
                .environment(queries)
        } else {
            PlaceholderSection(node: node, section: .lockboxes)
        }
    }
}

/// A create sheet to show: empty, or "Send Again" with an earlier lockbox's questions.
struct LockboxComposer: Identifiable {
    let id = UUID()
    var draft: LockboxDraft
}

/// The link just issued, kept while the screen is open: the only time it is known.
struct IssuedLockboxLink: Equatable {
    var lockboxID: String
    var title: String
    var from: String
    var text: String
    var hasOrigin: Bool
    var expires: Date

    init(_ issued: IssuedLockbox, from: String) {
        self.init(lockbox: issued.lockbox, from: from, text: issued.link?.absoluteString ?? issued.path,
                  hasOrigin: issued.link != nil)
    }

    init(lockbox: WsModel.Lockbox, from: String, text: String, hasOrigin: Bool) {
        lockboxID = lockbox.id
        title = LockboxRow(lockbox, holdsKey: true).title
        self.from = from
        self.text = text
        self.hasOrigin = hasOrigin
        expires = Date(timeIntervalSince1970: TimeInterval(lockbox.expiresAt))
    }
}

private struct LockboxesScreen: View {
    var node: Node
    var queries: NodeQueries
    var flows: LockboxCoordinator

    @Environment(AppModel.self) private var model
    @State private var selection: String?
    @State private var sortOrder = [KeyPathComparator(\LockboxRow.sortCreated, order: .reverse)]
    @State private var filter = ""
    @State private var showsInspector = true
    /// Lockbox ids this Mac holds a key for, read from the keychain index when the list changes, with where each key
    /// is kept (`LockboxKeyKind.displayName`).
    @State private var held: [String: String] = [:]
    @State private var composing: LockboxComposer?
    @State private var opening: LockboxRow?
    @State private var revoking: LockboxRow?
    @State private var deleting: LockboxRow?
    @State private var fresh: IssuedLockboxLink?
    @State private var problem: LockboxProblem?
    @State private var working = false

    private static let payload = Ws.Lockbox.List.Payload()

    var body: some View {
        let list = queries.query(Ws.Lockbox.List.self, Self.payload)
        let session = queries.query(Ws.Auth.IsAuthenticated.self)
        let rows = LockboxRow.rows(list.value?.lockboxes ?? [], held: Set(held.keys), filter: filter).sorted(using: sortOrder)

        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(eyebrow: node.displayName, title: LockboxCopy.sectionTitle, subtitle: NodeSection.lockboxes.summary) {
                let status = model.status(for: node)
                StatusBadge(label: status.label, tone: status.tone, pulse: status.isTransitional)
            }
            .padding([.horizontal, .top], Theme.pagePadding)
            .padding(.bottom, 16)

            VStack(alignment: .leading, spacing: 10) {
                if let fresh {
                    IssuedLockboxPanel(link: fresh, node: node) { self.fresh = nil }
                }
                if let problem {
                    HeaderBanner(tone: problem.tone.statusTone,
                                 text: "\(problem.title). \(problem.detail)")
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, fresh != nil || problem != nil ? 12 : 0)

            switch list.state {
            case .idle, .loading:
                LoadingPanel(subject: "lockboxes")
                    .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .failed(let error):
                ProblemPanel(problem: QueryProblem(error), node: node, subject: "your lockboxes") {
                    Task { await list.refresh() }
                }
                .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .loaded(let value, let at):
                StaleBanner(node: node, updatedAt: at, refreshError: list.refreshError, connected: queries.reach == .answers)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 12)
                if value.lockboxes.isEmpty {
                    Panel {
                        EmptyState(LockboxCopy.emptyTitle, systemImage: NodeSection.lockboxes.systemImage,
                                   message: LockboxCopy.emptyMessage) {
                            Button(LockboxCopy.newLockbox) { compose(LockboxDraft(from: signer(session))) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    Spacer(minLength: 0)
                } else {
                    table(rows)
                        .pageTable()
                        .fillsRemainingHeight()
                }
            }
        }
        .observing(list)
        .observing(session)
        .toolbarFilter($filter, prompt: "Filter Lockboxes")
        .tableInspector(isShown: $showsInspector, subject: rows.first { $0.id == selection }?.id) {
            inspector(rows: rows)
        }
        .toolbar { toolbar(session: session) }
        .answersPalette(when: session.value != nil) { target in
            guard target == .run(.newLockbox(node.id)) else { return false }
            compose(LockboxDraft(from: signer(session)))
            return true
        }
        .vaulthallaSheet(item: $composing) { composer in
            CreateLockboxSheet(node: node, flows: flows, draft: composer.draft) { issued, from in
                fresh = IssuedLockboxLink(issued, from: from)
                selection = issued.lockbox.id
                refreshHeld()
                list.invalidate()
            }
        }
        .vaulthallaSheet(item: $opening) { row in
            OpenLockboxSheet(node: node, row: row, flows: flows, onePassword: onePasswordAccess) {
                refreshHeld()
                list.invalidate()
            }
        }
        .confirmationDialog(revoking.map { LockboxCopy.revokeTitle($0.title) } ?? "", isPresented: present($revoking),
                            titleVisibility: .visible, presenting: revoking) { row in
            Button(LockboxCopy.revokeConfirm, role: .destructive) { Task { await finish(row, .revoke) } }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text(LockboxCopy.revokeMessage(sealed: row.state == .sealed))
        }
        .confirmationDialog(deleting.map { LockboxCopy.deleteTitle($0.title) } ?? "", isPresented: present($deleting),
                            titleVisibility: .visible, presenting: deleting) { row in
            Button(LockboxCopy.deleteConfirm, role: .destructive) { Task { await finish(row, .delete) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(LockboxCopy.deleteMessage)
        }
        .task {
            // This Mac's keys of lockboxes the node closed or no longer has go first; a node that can't answer keeps
            // them all (reconcile removes nothing then).
            _ = try? await flows.reconcile()
            refreshHeld()
        }
        .onChange(of: list.value?.lockboxes.map { "\($0.id) \($0.state)" }) { refreshHeld() }
        #if DEBUG
        .task { await debugHooks() }
        #endif
    }

    /// "Save to 1Password…" uses Recovery Keys' account (Settings → 1Password) and helper.
    private var onePasswordAccess: LockboxOnePasswordAccess {
        LockboxOnePasswordAccess(account: model.recoveryKeys.settings.account, writer: model.recoveryKeys.itemWriter)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private func toolbar(session: NodeQuery<Ws.Auth.IsAuthenticated>) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button(LockboxCopy.newLockbox, systemImage: "plus") { compose(LockboxDraft(from: signer(session))) }
                .labelStyle(.titleAndIcon)
                .keyboardShortcut("n", modifiers: [.command, .option])
                .help("Ask someone for a password or key (⌥⌘N)")
        }
        ToolbarItem(placement: .primaryAction) {
            InspectorButton(isShown: $showsInspector, hasSubject: selection != nil)
        }
    }

    // MARK: Table

    private func table(_ rows: [LockboxRow]) -> some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Lockbox", value: \.sortTitle) { row in
                HStack(spacing: 10) {
                    LockboxGlyph(row: row)
                    Text(row.title)
                        .foregroundStyle(row.isLive ? Color.fg : Color.fgSubtle)
                        .lineLimit(3)
                        .help(row.title)
                }
                .padding(.vertical, 3)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.accessibilityLabel)
            }
            .width(min: 202, ideal: 292)

            TableColumn("State", value: \.sortState) { row in
                HStack(spacing: 6) {
                    StatusSymbol(tone: row.tone.statusTone)
                    Text(row.stateLabel)
                        .foregroundStyle(.fgMuted)
                }
                .lineLimit(1)
                .help(row.stateDetail)
            }
            .width(min: 116, ideal: 124)

            TableColumn("Expires", value: \.sortDeadline) { row in
                Text(row.deadline.date.map(LockboxDate.short) ?? "—")
                    .foregroundStyle(row.deadline.date == nil ? Color.fgFaint : Color.fgMuted)
                    .monospacedDigit()
                    .help(row.deadline.meaning)
            }
            .width(min: 78, ideal: 100)

            TableColumn("Created", value: \.sortCreated) { row in
                Text(LockboxDate.short(row.created))
                    .foregroundStyle(.fgMuted)
                    .lineLimit(2)
                    .monospacedDigit()
            }
            .width(min: 78, ideal: 100)

            TableColumn("Opens On", value: \.sortOpener) { row in
                Label(row.opener.text, systemImage: row.opener.systemImage)
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(row.opensHere ? Color.fgMuted : Color.fgSubtle)
                    .lineLimit(2)
                    .help(row.opener.sentence)
            }
            .width(min: 112, ideal: 134)
        }
        .font(.secondaryText)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .vaulthallaSelection(selection)
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                rowMenu(row)
            }
        } primaryAction: { ids in
            guard let id = ids.first, let row = rows.first(where: { $0.id == id }) else { return }
            selection = id
            if row.canOpen { opening = row } else { showsInspector = true }
        }
        .onDeleteCommand {
            guard let selection, let row = rows.first(where: { $0.id == selection }) else { return }
            if row.canRevoke { revoking = row } else if row.canDelete { deleting = row }
        }
    }

    @ViewBuilder
    private func rowMenu(_ row: LockboxRow) -> some View {
        if row.canOpen {
            Button("Open…") { opening = row }
        }
        if row.canSendAgain {
            Button("Send Again…") { Task { await sendAgain(row) } }
        }
        if row.canRevoke {
            Divider()
            Button("Revoke…", role: .destructive) { revoking = row }
        }
        if row.canDelete {
            Divider()
            Button("Remove…", role: .destructive) { deleting = row }
        }
    }

    // MARK: Inspector

    @ViewBuilder
    private func inspector(rows: [LockboxRow]) -> some View {
        if let selection, let row = rows.first(where: { $0.id == selection }) {
            LockboxInspector(row: row, keyName: held[row.id], working: working,
                             onOpen: { opening = row }, onSendAgain: { Task { await sendAgain(row) } },
                             onRevoke: { revoking = row }, onDelete: { deleting = row })
                .id(row.id)
        } else {
            EmptyState("No lockbox selected", systemImage: "sidebar.trailing",
                       message: "Select a lockbox to see where it stands and who can open it.")
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: Actions

    private func compose(_ draft: LockboxDraft) {
        problem = nil
        composing = LockboxComposer(draft: draft)
    }

    /// The signed-in user's name, for "From".
    private func signer(_ session: NodeQuery<Ws.Auth.IsAuthenticated>) -> String {
        session.value?.user?.name ?? ""
    }

    /// The same questions again with a new key and link: the template this Mac kept when it still holds the key,
    /// else the node's copy (the person reviews it before sending), else only the title.
    private func sendAgain(_ row: LockboxRow) async {
        problem = nil
        let from = signer(queries.query(Ws.Auth.IsAuthenticated.self))
        var text = (try? flows.store.read(node: node.id, lockbox: row.id))?.template
        if text == nil { text = (try? await flows.lockboxes.get(id: row.id))?.template }
        if let text, let template = try? LockboxTemplate.parse(text) {
            compose(LockboxDraft(template: template, from: from))
        } else {
            var draft = LockboxDraft(from: from)
            draft.title = row.title
            compose(draft)
        }
    }

    private func finish(_ row: LockboxRow, _ how: LockboxFinish) async {
        problem = nil
        working = true
        defer { working = false }
        do {
            try await flows.finish(row.id, how)
            if fresh?.lockboxID == row.id { fresh = nil }
            if how == .delete, selection == row.id { selection = nil }
        } catch {
            problem = LockboxCopy.problem(error)
        }
        refreshHeld()
        queries.query(Ws.Lockbox.List.self, Self.payload).invalidate()
    }

    private func refreshHeld() {
        let ids = (try? flows.store.lockboxIDs(node: node.id)) ?? []
        let kept = ids.compactMap { id in flows.keyKind(for: id).map { (id, $0.displayName) } }
        held = Dictionary(kept, uniquingKeysWith: { first, _ in first })
    }

    private func present(_ item: Binding<LockboxRow?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    #if DEBUG
    /// `-VHDebugLockbox <id>` selects a lockbox; `-VHDebugLockboxSheet create|issued` opens the create sheet or shows
    /// the one-time link panel (DebugSnapshot).
    private func debugHooks() async {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: "VHDebugLockbox") { selection = id }
        switch defaults.string(forKey: "VHDebugLockboxSheet") {
        case "create":
            var draft = LockboxDraft(from: "Ada (preview)")
            draft.add(.websiteLogin)
            compose(draft)
        case "issued":
            let list = queries.query(Ws.Lockbox.List.self, Self.payload)
            while list.value == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            guard let lockbox = list.value?.lockboxes.first(where: { $0.state == WsModel.Lockbox.State.open }) else { return }
            let token = "vhl_\(lockbox.id)_" + String(repeating: "p", count: 52)
            fresh = IssuedLockboxLink(lockbox: lockbox, from: "Ada (preview)",
                                      text: "/lockbox#\(token).preview-key-not-real", hasOrigin: false)
        default:
            break
        }
    }
    #endif
}

/// A lock glyph, open while the request is live, dimmed once it is finished.
struct LockboxGlyph: View {
    var row: LockboxRow
    var size: CGFloat = 26

    var body: some View {
        let ready = row.canOpen
        Image(systemName: ready ? "lock.open" : (row.isLive ? "lock" : "lock.slash"))
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(ready ? StatusTone.ok.color : (row.isLive ? Color.accentText : Color.fgSubtle))
            .frame(width: size, height: size)
            .background(row.isLive ? Color.accentSoft : Color.surface2,
                        in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .strokeBorder(row.isLive ? Color.accentLine : Color.line, lineWidth: 1)
            }
            .accessibilityHidden(true)
    }
}

#if DEBUG
#Preview("Lockboxes (preview data)") {
    let model = PreviewSamples.liveModel()
    LockboxesView(node: PreviewSamples.nodes[1])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1200, height: 640)
}
#endif
