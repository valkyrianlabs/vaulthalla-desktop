import AppKit
import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

extension AppModel {
    /// Whether this Mac's account may read the node's audit trail; false until the node has said so (``SwiftUICore/View/readsRole(on:)``).
    func mayReadAudits(on node: Node) -> Bool {
        liveQueries(for: node)?.query(Ws.Auth.IsAuthenticated.self).value?.user?.mayReadAudits == true
    }

    /// Shows an account of the node under Access ▸ Users.
    func openPerson(_ id: Int64, on node: NodeID) {
        personToShow = id
        selectNode(node, section: .access)
    }

    /// Opens a health finding beside the node's Overview.
    func openFinding(_ id: String, on node: NodeID) {
        healthPage = .summary
        healthTarget = nil
        selectNode(node, section: .overview)
        inspect(id, on: node)
    }
}

private extension WsModel.SessionUser {
    var mayReadAudits: Bool { adminRole.permissions.contains { $0.value && $0.qualified == "admin.audits.view" } }
}

extension View {
    /// Reads what this Mac's account may do on the node, which decides whether the sidebar lists its Audit Trail.
    func readsRole(on node: Node) -> some View { modifier(RoleReader(node: node)) }
}

private struct RoleReader: ViewModifier {
    var node: Node
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        let queries = model.nodeProtocol(for: node.id)?.supports(command: .auditList) == .yes ? model.liveQueries(for: node) : nil
        content.task(id: queries.map(ObjectIdentifier.init)) { await queries?.query(Ws.Auth.IsAuthenticated.self).observe() }
    }
}

/// A server's audit trail (`audit.list`, `audit.verify`, `audit.export`): who did what, when, from where and how it ended, as the
/// server recorded it. Only to read: nothing here changes or removes an entry.
struct AuditView: View {
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.liveQueries(for: node) {
            if queries.supports(command: .auditList) == .yes {
                let session = queries.query(Ws.Auth.IsAuthenticated.self)
                allowed(session, queries)
                    .observing(session)
                    .environment(queries)
            } else {
                page {
                    Panel {
                        EmptyState("\(node.displayName) needs a newer Vaulthalla", systemImage: "arrow.triangle.2.circlepath",
                                   message: "Its version doesn’t let Desktop read the audit trail. Update Vaulthalla on the server to see it here.")
                    }
                }
            }
        } else {
            PlaceholderSection(node: node, section: .audit)
        }
    }

    @ViewBuilder
    private func allowed(_ session: NodeQuery<Ws.Auth.IsAuthenticated>, _ queries: NodeQueries) -> some View {
        switch session.state {
        case .idle, .loading: page { LoadingPanel(subject: "the audit trail") }
        case .failed(let error):
            page { ProblemPanel(problem: QueryProblem(error), node: node, subject: "the audit trail") { Task { await session.refresh() } } }
        case .loaded(let answer, _):
            if answer.user?.mayReadAudits == true {
                AuditScreen(node: node, queries: queries).id(ObjectIdentifier(queries))
            } else {
                page {
                    Panel {
                        EmptyState("You don’t have access to the audit trail on \(node.displayName)", systemImage: "lock",
                                   message: "It takes a role that may view audits. Roles are given on the server, under Access.")
                    }
                }
            }
        }
    }

    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        NodePage(node: node, section: .audit) { content() }
    }
}

private struct AuditScreen: View {
    var node: Node
    var queries: NodeQueries

    @Environment(AppModel.self) private var model
    @State private var trail: AuditTrail
    /// What is in the search field; the filter follows once the typing pauses, since an action in it is asked for.
    @State private var search = ""
    @State private var selection: Int64?
    @State private var showsInspector = true
    @State private var export: ExportState?

    enum ExportState: Equatable {
        case running
        case saved(URL, Int64)
        case failed(String)
    }

    init(node: Node, queries: NodeQueries) {
        self.node = node
        self.queries = queries
        _trail = State(initialValue: AuditTrail(queries))
    }

    var body: some View {
        let newest = trail.newest
        let vaults = queries.query(Ws.Storage.Vault.List.self)
        let people = queries.query(Ws.Auth.Users.List.self)
        let devices = queries.query(Ws.Device.List.self, .init(all: false))
        let names = AuditNames(vaults: vaults.value?.vaults ?? [], people: people.value?.users ?? [], devices: devices.value?.devices ?? [])
        let words = trail.filter.words
        let loaded = trail.entries(names)
        let entries = words.isEmpty ? loaded : loaded.filter { $0.has(words) }

        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(eyebrow: node.displayName, title: NodeSection.audit.title, subtitle: NodeSection.audit.summary) {
                let status = model.status(for: node)
                StatusBadge(label: status.label, tone: status.tone, pulse: status.isTransitional)
            }
            .padding(.top, Theme.pagePadding)
            .padding(.bottom, 16)

            AuditCheckBar(check: trail.check, isConnected: queries.isConnected)
                .padding(.bottom, 12)
            if let export { AuditExportNotice(state: export) { self.export = nil }.padding(.bottom, 12) }
            AuditFilterBar(filter: $trail.filter, search: $search, names: names, people: people.value?.users ?? [])
                .padding(.bottom, 10)
        }
        .padding(.horizontal, Theme.pagePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(Below { content(newest, entries: entries) })
        // Before the inspector's split view: its text, measured at no width, would make the page thousands of points tall (issue #156).
        .fillsDetailColumn()
        .observing(newest)
        .observing(vaults)
        .observing(people)
        .observing(devices)
        .onChange(of: newest.updatedAt, initial: true) { withAnimation(Motion.fade()) { trail.absorb() } }
        .task(id: search) {
            guard search != trail.filter.search else { return }
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            if !Task.isCancelled { trail.filter.search = search }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search Entries")
        .tableInspector(isShown: $showsInspector, subject: entries.first { $0.id == selection }?.id, min: 320, ideal: 380, max: 520) {
            if let entry = entries.first(where: { $0.id == selection }) {
                AuditInspector(entry: entry, node: node, names: names)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Export…", systemImage: "square.and.arrow.up") { Task { await save() } }
                    .disabled(export == .running || !queries.isConnected || queries.supports(command: .auditExport) == .no)
                    .help("Save the trail of the chosen time to a file that can be checked elsewhere")
            }
            ToolbarItem(placement: .primaryAction) {
                InspectorButton(isShown: $showsInspector, hasSubject: entries.contains { $0.id == selection })
            }
        }
        #if DEBUG
        .task { await debugHooks() }
        #endif
    }

    // MARK: The list

    @ViewBuilder
    private func content(_ newest: NodeQuery<Ws.Audit.List>, entries: [AuditEntry]) -> some View {
        if case .failed(let error) = newest.state {
            ProblemPanel(problem: QueryProblem(error), node: node, subject: "the audit trail") { Task { await newest.refresh() } }
                .padding(.horizontal, Theme.pagePadding)
            Spacer(minLength: 0)
        } else if trail.shown == nil {
            LoadingPanel(subject: "the audit trail").padding(.horizontal, Theme.pagePadding)
            Spacer(minLength: 0)
        } else {
            if let at = newest.updatedAt {
                StaleBanner(node: node, updatedAt: at, refreshError: newest.refreshError, connected: queries.isConnected)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, !queries.isConnected || newest.refreshError != nil ? 10 : 0)
            }
            if entries.isEmpty, trail.isCurrent {
                empty.padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            } else {
                table(entries)
                    .pageTable()
                    .fillsRemainingHeight()
                    // The entries of the filter before, until the new ones are here.
                    .opacity(trail.isCurrent ? 1 : 0.45)
                    .animation(Motion.fade(), value: trail.isCurrent)
                AuditFooter(trail: trail, matching: entries.count, isConnected: queries.isConnected)
            }
        }
    }

    private var empty: some View {
        Panel {
            if !trail.filter.words.isEmpty {
                EmptyState("No loaded entry has “\(trail.filter.search)”", systemImage: "magnifyingglass",
                           message: "The search looks through the \(Format.count(Int64(trail.events.count))) entries loaded so far. The server finds an action by its start, such as auth.login.") {
                    if trail.hasOlder { AuditOlderButton(trail: trail, isConnected: queries.isConnected) }
                    Button("Clear Search") { search = "" }
                }
            } else if trail.filter.isNarrowed {
                EmptyState("Nothing matches these filters", systemImage: "line.3.horizontal.decrease", message: "The server recorded nothing like that.") {
                    Button("Show Everything", action: clear)
                }
            } else {
                EmptyState("Nothing is recorded yet", systemImage: NodeSection.audit.systemImage,
                           message: "Sign-ins, changes and refusals appear here as they happen.")
            }
        }
    }

    private func clear() {
        search = ""
        trail.filter.clear()
    }

    private func table(_ entries: [AuditEntry]) -> some View {
        Table(entries, selection: $selection) {
            TableColumn("What Happened") { entry in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: entry.kind.symbol)
                        .foregroundStyle(.fgSubtle)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.styledSentence)
                            .font(.bodyText)
                            .foregroundStyle(.fg)
                            .lineLimit(2)
                        Text([entry.kind.title, entry.origin].compactMap(\.self).joined(separator: " · "))
                            .foregroundStyle(.fgSubtle)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                .help(entry.sentence)
                .onAppear { Task { await trail.reached(entry.id) } }
            }
            .width(min: 280, ideal: 380)

            TableColumn("Outcome") { entry in
                HStack(spacing: 6) {
                    StatusSymbol(tone: entry.outcome.tone)
                    Text(entry.outcome.title)
                        .foregroundStyle(entry.outcome.isTrouble ? entry.outcome.tone.color : Color.fgMuted)
                }
                .lineLimit(1)
            }
            .width(min: 100, ideal: 108, max: 150)

            TableColumn("When") { entry in
                Text(AuditWords.when(entry.at))
                    .foregroundStyle(.fgMuted)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(AuditWords.moment(entry.at))
            }
            .width(min: 142, ideal: 156, max: 200)
        }
        .font(.secondaryText)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .vaulthallaSelection(selection)
        .scrollContentBackground(.hidden)
        .onKeyPress(.escape) {
            guard showsInspector, selection != nil else { return .ignored }
            showsInspector = false
            return .handled
        }
        .contextMenu(forSelectionType: Int64.self) { ids in
            if let id = ids.first, let entry = entries.first(where: { $0.id == id }) { menu(entry) }
        } primaryAction: { ids in
            selection = ids.first
            showsInspector = true
        }
    }

    @ViewBuilder
    private func menu(_ entry: AuditEntry) -> some View {
        if let person = entry.personID, let who = entry.who {
            Button("Show Only What \(who) Did") { trail.filter.person = person }
        }
        if let id = entry.vaultID, let vault = entry.vault {
            Button("Show Only \(vault)") { trail.filter.vault = id }
        }
        if entry.kind != .other {
            Button("Show Only \(entry.kind.title)") { trail.filter.kind = entry.kind }
        }
        Divider()
        Button("Copy") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.copyText, forType: .string)
        }
    }

    // MARK: Export

    /// Where first, then the server is asked: an export is recorded in the trail, so none happens for a cancelled panel.
    private func save() async {
        let panel = NSSavePanel()
        panel.title = "Export the Audit Trail"
        panel.message = (trail.filter.period == .any ? "Saves the whole trail" : "Saves the entries of the chosen time; other filters don’t apply")
            + ", with the signatures that prove it. The server records the export."
        panel.nameFieldStringValue = "vaulthalla-audit-\(Date.now.formatted(.iso8601.year().month().day())).ndjson"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        export = .running
        do {
            let answer = try await trail.export()
            let text = Data(answer.ndjson.utf8)
            try await Task.detached { try text.write(to: url, options: .atomic) }.value
            export = .saved(url, answer.events)
        } catch let error as WsError {
            export = .failed(error.sentence)
        } catch {
            export = .failed(error.localizedDescription)
        }
    }

    #if DEBUG
    private func debugHooks() async {
        let id = Int64(UserDefaults.standard.integer(forKey: "VHDebugAuditSelect"))
        guard let scene = AuditPreviewData.scene else { return selection = id > 0 ? id : nil }
        switch scene {
        case .nothing: trail.filter.vault = 5
        case .search: search = "maya"
        case .intact, .broken, .checking: await trail.check.refresh()
        case .lost:
            try? await Task.sleep(for: .seconds(1))
            queries.connectionChanged(online: false)
        case .stuck:
            try? await Task.sleep(for: .seconds(1))
            await trail.loadOlder()
        default: break
        }
        if id > 0 { selection = id }
    }
    #endif
}

/// Puts `content` under the page's fixed part without that part's margins.
private struct Below<Under: View>: ViewModifier {
    @ViewBuilder var under: () -> Under

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content
            under()
        }
    }
}

// MARK: - Around the list

/// Whether nobody tampered with the trail: what the server's own check said, and when it was asked. Never by itself, since a
/// check reads the whole trail and is recorded in it.
private struct AuditCheckBar: View {
    var check: NodeQuery<Ws.Audit.Verify>
    var isConnected: Bool

    var body: some View {
        let verdict = check.value.map { AuditVerdict($0.verification) }
        Group {
            if let verdict, !verdict.isIntact {
                Callout(tone: .danger) {
                    LeadingAndTrailing(minLeading: 260, alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verdict.title).font(.groupTitle).foregroundStyle(StatusTone.danger.color)
                            Text(verdict.text).foregroundStyle(.fg)
                            ForEach(Array(verdict.problems.prefix(3).enumerated()), id: \.offset) { Text($1).foregroundStyle(.fg).textSelection(.enabled) }
                            if verdict.problems.count > 3 { Text("And \(verdict.problems.count - 3) more.").foregroundStyle(.fgMuted) }
                            line.font(.secondaryText).foregroundStyle(.fgMuted)
                        }
                        button("Check Again")
                    }
                }
            } else {
                LeadingAndTrailing(minLeading: 300) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if verdict != nil { StatusSymbol(tone: .ok) }
                        VStack(alignment: .leading, spacing: 1) {
                            if let verdict { Text(verdict.title).font(.bodyText).foregroundStyle(.fg) }
                            if let verdict, !verdict.text.isEmpty { Text(verdict.text).monospacedDigit() }
                            line
                        }
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                    }
                    button(verdict == nil ? "Verify" : "Check Again")
                }
            }
        }
        .animation(Motion.fade(), value: verdict)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var line: some View {
        if check.isFetching {
            Text("Checking every entry…")
        } else if let error = check.error {
            Text("The check didn’t finish: \(error.sentence)" + (check.updatedAt.map { " This is from \(AuditWords.when($0))." } ?? "")).toned(.warn)
        } else if let at = check.updatedAt {
            Text("Checked \(AuditWords.when(at).lowercasedFirst)").monospacedDigit()
        } else {
            Text("Each entry is chained to the one before it. Verify has the server check that none was changed or removed.")
        }
    }

    private func button(_ title: String) -> some View {
        HStack(spacing: 8) {
            if check.isFetching { ProgressView().controlSize(.small) }
            Button(title) { Task { await check.refresh() } }
                .disabled(check.isFetching || !isConnected)
                .help("Recomputes the whole trail on the server and checks its signatures")
        }
        .controlSize(.small)
    }
}

/// How much of the trail is loaded, and the way to the rest.
private struct AuditFooter: View {
    var trail: AuditTrail
    var matching: Int
    var isConnected: Bool

    var body: some View {
        HStack(spacing: 8) {
            if trail.isLoadingOlder || !trail.isCurrent { ProgressView().controlSize(.small) }
            if let error = trail.olderError {
                Text("Older entries didn’t load: \(error.sentence)").toned(.warn).lineLimit(1)
            } else {
                Text(text).lineLimit(1)
            }
            Spacer(minLength: 8)
            if trail.hasOlder, !trail.isLoadingOlder { AuditOlderButton(trail: trail, isConnected: isConnected).controlSize(.small) }
        }
        .font(.secondaryText)
        .foregroundStyle(.fgSubtle)
        .monospacedDigit()
        .padding(.horizontal, Theme.pagePadding)
        .frame(height: 40)
        .overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 1) }
    }

    private var text: String {
        if !trail.isCurrent { return "Asking the server…" }
        if trail.isLoadingOlder { return "Loading older entries…" }
        let loaded = Format.count(Int64(trail.events.count)), entries = trail.events.count == 1 ? "entry" : "entries"
        if !trail.filter.words.isEmpty { return "\(Format.count(Int64(matching))) of \(loaded) loaded \(entries)" + (trail.hasOlder ? "" : ", which is all there are") }
        guard trail.hasOlder, let last = trail.events.last else { return trail.filter.isNarrowed ? "All \(loaded) \(entries) that match" : "The whole trail: \(loaded) \(entries)" }
        return "The newest \(loaded) \(entries), back to \(AuditWords.when(Date(timeIntervalSince1970: TimeInterval(last.occurredUs) / 1_000_000)).lowercasedFirst)"
    }
}

private struct AuditOlderButton: View {
    var trail: AuditTrail
    var isConnected: Bool

    var body: some View {
        Button(trail.olderError != nil ? "Try Again" : trail.filter.words.isEmpty ? "Load Older" : "Search Older Entries") {
            Task { await trail.loadOlder() }
        }
        .disabled(trail.isLoadingOlder || !isConnected)
    }
}

private struct AuditExportNotice: View {
    var state: AuditScreen.ExportState
    var dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch state {
            case .running:
                ProgressView().controlSize(.small)
                Text("Exporting the trail…")
                Spacer(minLength: 0)
            case .saved(let url, let count):
                StatusSymbol(tone: .ok)
                Text("Saved \(Format.count(count)) \(count == 1 ? "entry" : "entries") to \(url.lastPathComponent)").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                close
            case .failed(let why):
                StatusSymbol(tone: .danger)
                Text("The trail wasn’t exported: \(why)").lineLimit(3)
                Spacer(minLength: 0)
                close
            }
        }
        .font(.secondaryText)
        .foregroundStyle(.fgMuted)
        .controlSize(.small)
    }

    private var close: some View {
        Button("Dismiss", systemImage: "xmark", action: dismiss)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Dismiss")
    }
}

// MARK: - Words and tones

extension AuditOutcome {
    var tone: StatusTone {
        switch self {
        case .succeeded: .ok
        case .failed: .danger
        case .refused: .warn
        case .noted, .other: .unknown
        }
    }

    var isTrouble: Bool { self == .failed || self == .refused }
}

extension AuditEntry {
    /// The sentence with who did it standing out, where it begins with that.
    var styledSentence: AttributedString {
        var text = AttributedString(sentence)
        if let who, sentence.hasPrefix(who), let range = text.range(of: who) { text[range].font = .bodyText.weight(.semibold) }
        return text
    }

    var copyText: String {
        [AuditWords.moment(at), sentence, outcome.title, origin.map { "From: \($0)" }, action, "Entry \(id)"].compactMap(\.self).joined(separator: "\n")
    }
}

extension WsError {
    /// Why something that only reads or saves didn't come about.
    @MainActor var sentence: String {
        switch QueryProblem(self) {
        case .offline: "the server isn’t connected."
        case .noAnswerYet: "the server hasn’t answered."
        case .mismatch: CompatibilityWords.shortMismatch(legacy: false)
        default: message
        }
    }
}

private extension String {
    /// "checked today, …" in the middle of a line.
    var lowercasedFirst: String { hasPrefix("Today") || hasPrefix("Yesterday") ? prefix(1).lowercased() + dropFirst() : self }
}

#if DEBUG
#Preview("Audit trail (preview data)") {
    AuditView(node: PreviewSamples.nodes[1])
        .environment(PreviewSamples.liveModel())
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1200, height: 700)
}

#Preview("No access (preview data)") {
    AuditView(node: PreviewSamples.nodes[3])
        .environment(PreviewSamples.liveModel())
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 900, height: 520)
}
#endif
