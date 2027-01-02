import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// A node's Mirrored Vaults page (the web console's Linked servers › Mirrored vaults): every vault mirrored with a
/// linked server and every start in progress (`mirror.list`, super admins), and one vault's detail
/// (``MirrorDetailView``). Read-only for now: the actions arrive in ``MirrorActionsBar``.
struct MirroredVaultsView: View {
    var node: Node

    @Environment(AppModel.self) private var model
    /// The vault whose detail was open last: back on the list, its row has the keyboard.
    @State private var returnedFrom: Int64?

    var body: some View {
        if let queries = model.liveQueries(for: node) {
            Group {
                if let focus = model.mirrorFocus, focus.node == node.id {
                    MirrorDetailView(node: node, queries: queries, vaultID: focus.vaultID)
                        .id(focus.vaultID)
                } else {
                    MirrorListScreen(node: node, queries: queries, returnedFrom: returnedFrom)
                }
            }
            .onChange(of: model.mirrorFocus) { old, _ in returnedFrom = old?.vaultID }
            .environment(queries)
            #if DEBUG
            .task { openDebugMirror() }
            #endif
        } else {
            PlaceholderSection(node: node, section: .mirroredVaults)
        }
    }

    #if DEBUG
    /// `-VHDebugMirror <vault id>` opens that vault's mirror detail (DebugSnapshot).
    private func openDebugMirror() {
        let id = Int64(UserDefaults.standard.integer(forKey: "VHDebugMirror"))
        guard id > 0, model.mirrorFocus == nil else { return }
        model.openMirror(id, on: node.id)
    }
    #endif
}

// MARK: - List

/// The polls: a mirror's state moves on its own (the link, the first copy, the core), so a light one, faster on a
/// detail while something runs (the console's 15 s and 5 s).
enum MirrorPolling {
    static let list: Duration = .seconds(15)
    static let running: Duration = .seconds(5)
}

private struct MirrorListScreen: View {
    var node: Node
    var queries: NodeQueries
    var returnedFrom: Int64?

    @Environment(AppModel.self) private var model
    @State private var selection: MirrorListRow.ID?
    @FocusState private var isTableFocused: Bool
    @State private var sortOrder: [KeyPathComparator<MirrorListRow>] = [KeyPathComparator(\.order)]
    @State private var filter = ""
    @State private var adding = false
    @State private var offeringOpaque = false
    /// The header's buttons have no room beside its text with all their words.
    @State private var isNarrow = false

    var body: some View {
        let list = queries.query(Ws.Mirror.List.self)
        let peers = queries.query(Ws.Peer.List.self, .init(all: true))
        let linked = (peers.value?.peers ?? []).filter { !$0.revoked }
        let mirrored = (list.value?.vaults ?? []).map(MirroredVault.init)
        // Opaque copies (server #554): only on a node whose hello lists them; the panels read the list themselves.
        let opaqueSupported = OpaqueCopies.supported(queries.supports(command: .mirrorOpaqueList))
        let opaque = opaqueSupported ? queries.query(Ws.Mirror.Opaque.List.self) : nil

        FillingPage {
            SectionHeader(eyebrow: node.displayName, title: MirrorCopy.title, subtitle: MirrorCopy.description) {
                HStack(spacing: 12) {
                    let status = model.status(for: node)
                    StatusBadge(label: status.label, tone: status.tone, pulse: status.isTransitional)
                    Button { offeringOpaque = true } label: {
                        let label = Label(OpaqueMirrorCopy.offerOpen, systemImage: "lock.rectangle.on.rectangle")
                        if isNarrow { label.labelStyle(.iconOnly) } else { label }
                    }
                        .disabled(!opaqueSupported || linked.isEmpty || opaque?.value == nil)
                        .help(!opaqueSupported || opaque?.error?.isUnknownCommand == true ? OpaqueMirrorCopy.olderServer
                            : linked.isEmpty ? MirrorCopy.noLinksBody : "\(OpaqueMirrorCopy.offerOpen). \(OpaqueMirrorCopy.offerDescription)")
                    Button(MirrorOfferCopy.addAction, systemImage: "plus") { adding = true }
                        .buttonStyle(.borderedProminent)
                        .tint(.accentFill)
                        .disabled(linked.isEmpty || list.value == nil)
                        .help(linked.isEmpty ? MirrorCopy.noLinksBody : MirrorOfferCopy.addDescription)
                }
            }
            .padding([.horizontal, .top], Theme.pagePadding)
            .padding(.bottom, 16)
            // The header, the offers and the settings keep their lines; a short table takes what is left.
            .layoutPriority(1)

            switch list.state {
            case .idle, .loading:
                LoadingPanel(subject: "mirrored vaults")
                    .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .failed(let error):
                failure(error, list: list)
                    .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .loaded(let value, let at):
                StaleBanner(node: node, updatedAt: at, refreshError: list.refreshError, connected: queries.reach == .answers)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 12)
                MirrorOffersPanel(queries: queries, rows: mirrored,
                                  peerNames: Dictionary(linked.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }))
                    .padding(.horizontal, Theme.pagePadding)
                    .layoutPriority(1)
                // Shown only while a linked server's relink waits for an answer here.
                MirrorRelinkRequestsPanel(queries: queries)
                    .padding(.horizontal, Theme.pagePadding)
                    .layoutPriority(1)
                // Shown only while a linked server's opaque copy offer waits for an answer here.
                OpaqueCopiesPanel(queries: queries, part: .waiting)
                    .padding(.horizontal, Theme.pagePadding)
                    .layoutPriority(1)
                if value.vaults.isEmpty {
                    MirrorsEmptyState(queries: queries)
                        .padding(.horizontal, Theme.pagePadding)
                    opaqueCopies
                    linkSettings(linked, rows: mirrored)
                    Spacer(minLength: 0)
                } else {
                    let shown = rows(value.vaults)
                    table(shown)
                        .pageTable()
                        .showsEveryRow(of: shown.count)
                        .task(id: returnedFrom) {
                            guard let returnedFrom, let row = shown.first(where: { $0.vault.vaultID == returnedFrom }) else { return }
                            selection = row.id
                            isTableFocused = true
                        }
                    opaqueCopies
                    linkSettings(linked, rows: mirrored)
                }
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 800 } action: { isNarrow = $0 }
        .observing(list, polling: MirrorPolling.list)
        .observing(peers, polling: MirrorPolling.list)
        .vaulthallaSheet(isPresented: $adding) {
            AddMirrorSheet(queries: queries, mirrored: mirrored, peers: linked)
        }
        .vaulthallaSheet(isPresented: $offeringOpaque) {
            OfferOpaqueCopySheet(queries: queries, mirrored: mirrored, peers: linked.map(OpaqueCopies.OfferPeer.init))
        }
        #if DEBUG
        .task(id: linked.count + mirrored.count) {
            if !adding, MirrorDebugSheet.requested == "add", !linked.isEmpty, list.value != nil { adding = true }
        }
        #endif
        .toolbarFilter($filter, prompt: "Filter Vaults")
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    /// The opaque copies this server offers, publishes to and holds (the console's panel after the table); shown only
    /// while one is listed.
    private var opaqueCopies: some View {
        OpaqueCopiesPanel(queries: queries, part: .copies)
            .padding(.horizontal, Theme.pagePadding)
            .layoutPriority(1)
    }

    /// The console's Per linked server panel, under the table.
    @ViewBuilder
    private func linkSettings(_ linked: [Ws.Peer.List.Response.Peer], rows: [MirroredVault]) -> some View {
        if !linked.isEmpty {
            MirrorLinkSettingsPanel(queries: queries, peers: linked, rows: rows)
                .padding(.horizontal, Theme.pagePadding)
                .padding(.top, 8)
                .padding(.bottom, 14)
                .layoutPriority(1)
        }
    }

    @ViewBuilder
    private func failure(_ error: WsError, list: NodeQuery<Ws.Mirror.List>) -> some View {
        if case .denied = error {
            Panel {
                EmptyState("Super admins only", systemImage: "lock", message: MirrorCopy.denied)
            }
        } else {
            ProblemPanel(problem: QueryProblem(error), node: node, subject: "mirrored vaults") {
                Task { await list.refresh() }
            }
        }
    }

    // MARK: Table

    private func table(_ rows: [MirrorListRow]) -> some View {
        FittedColumns { (columns: Set<MirrorColumn>) in
            Table(rows, selection: selectionOpening(rows), sortOrder: $sortOrder) {
                TableColumn(MirrorCopy.colVault, value: \.sortName) { row in
                    HStack(spacing: 10) {
                        MirrorGlyph(role: row.vault.role)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.vault.displayName)
                                .foregroundStyle(.fg)
                            let place = [columns.contains(.role) ? nil : MirrorModel.roleText(row.vault.role).label,
                                         columns.contains(.server) ? nil : MirrorModel.peerName(row.vault)].compactMap(\.self)
                            if !place.isEmpty {
                                Text(place.joined(separator: " · "))
                                    .foregroundStyle(.fgSubtle)
                                    .help(place.joined(separator: " · "))
                            }
                        }
                        .lineLimit(2)
                    }
                    .padding(.vertical, 4)
                    .help(row.vault.vaultID > 0 ? "" : "Not created on this server yet")
                }
                .sized(MirrorColumn.vault)

                if columns.contains(.server) {
                    TableColumn(MirrorCopy.colServer, value: \.sortServer) { row in
                        Text(MirrorModel.peerName(row.vault))
                            .foregroundStyle(row.vault.peer == nil ? Color.fgFaint : Color.fgMuted)
                            .lineLimit(3)
                    }
                    .sized(MirrorColumn.server)
                }

                if columns.contains(.role) {
                    TableColumn(MirrorCopy.colRole, value: \.sortRole) { row in
                        MirrorRoleBadge(role: row.vault.role)
                    }
                    .sized(MirrorColumn.role)
                }

                TableColumn(MirrorCopy.colState, value: \.status.label) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        StatusBadge(label: row.status.label, tone: row.status.tone.statusTone)
                        // A table gives its texts one line unless they say otherwise.
                        Text(row.status.sentence)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                            .lineLimit(12)
                    }
                    .padding(.vertical, 4)
                }
                .sized(MirrorColumn.state)

                TableColumn(MirrorCopy.colPending, value: \.sortPending) { row in
                    pending(row.vault)
                }
                .sized(MirrorColumn.pending)

                if columns.contains(.confirmed) {
                    TableColumn(MirrorCopy.colConfirmed, value: \.sortConfirmed) { row in
                        confirmed(row.vault).lineLimit(2)
                    }
                    .sized(MirrorColumn.confirmed)
                }

                TableColumn(MirrorCopy.colLink, value: \.sortLink) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        MirrorLinkLabel(link: row.vault.link)
                        if !columns.contains(.confirmed), row.vault.hasMirrorRecord {
                            Text(row.vault.confirmedAt.map { "Confirmed \(Format.relative(epoch: $0))" } ?? MirrorCopy.confirmedNever)
                                .foregroundStyle(.fgSubtle)
                                .lineLimit(3)
                                .help(row.vault.confirmedAt.map { MirrorFormat.date($0) } ?? "")
                        }
                    }
                }
                .sized(MirrorColumn.link)
            }
            .font(.secondaryText)
            .focused($isTableFocused)
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .vaulthallaSelection(selection)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: MirrorListRow.ID.self) { ids in
                if let id = ids.first, let row = rows.first(where: { $0.id == id }), row.vault.vaultID > 0 {
                    Button("Show Details") { model.openMirror(row.vault.vaultID, on: node.id) }
                }
            } primaryAction: { ids in
                if let id = ids.first, let row = rows.first(where: { $0.id == id }), row.vault.vaultID > 0 {
                    model.openMirror(row.vault.vaultID, on: node.id)
                }
            }
        }
    }

    /// A row opens its detail when clicked, as the console's rows are links; a start whose vault doesn't exist here
    /// yet has none and only selects. The arrow keys walk the rows, and Return opens one.
    private func selectionOpening(_ rows: [MirrorListRow]) -> Binding<MirrorListRow.ID?> {
        Binding(
            get: { selection },
            set: { id in
                selection = id
                if NSApp.currentEvent?.type == .keyDown { return }
                if let id, let row = rows.first(where: { $0.id == id }), row.vault.vaultID > 0 {
                    model.openMirror(row.vault.vaultID, on: node.id)
                }
            })
    }

    @ViewBuilder
    private func pending(_ vault: MirroredVault) -> some View {
        if !vault.hasMirrorRecord {
            Text("—").foregroundStyle(.fgFaint)
        } else if vault.pendingChanges > 0 {
            Text(Format.count(vault.pendingChanges))
                .toned(.warn)
                .monospacedDigit()
                .help(vault.role == .core ? "Changes numbered here that the mirror hasn't acknowledged yet"
                    : "Changes made here that the core hasn't confirmed yet")
        } else {
            Text(MirrorCopy.pendingNone).foregroundStyle(.fgFaint)
        }
    }

    @ViewBuilder
    private func confirmed(_ vault: MirroredVault) -> some View {
        if !vault.hasMirrorRecord {
            Text("—").foregroundStyle(.fgFaint)
        } else if let at = vault.confirmedAt {
            Text(Format.relative(epoch: at))
                .foregroundStyle(.fgMuted)
                .help(MirrorFormat.date(at))
        } else {
            Text(MirrorCopy.confirmedNever).foregroundStyle(.fgSubtle)
        }
    }

    private func rows(_ vaults: [Ws.Mirror.List.Response.Vault]) -> [MirrorListRow] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let ordered = MirrorModel.sorted(vaults.map(MirroredVault.init))
        return ordered.enumerated()
            .map { MirrorListRow(vault: $1, order: $0) }
            .filter { needle.isEmpty || $0.searchText.contains(needle) }
            .sorted(using: sortOrder)
    }
}

/// One row of the table: the vault with its state in words, and what the columns sort by.
private nonisolated struct MirrorListRow: Identifiable {
    var vault: MirroredVault
    /// The console's order (live ones first, then starts, orphans and ended ones).
    var order: Int
    var status: MirrorModel.Status

    init(vault: MirroredVault, order: Int) {
        self.vault = vault
        self.order = order
        self.status = MirrorModel.status(vault, MirrorFormat.facts(vault))
    }

    var id: String { vault.id }
    var sortName: String { vault.displayName.lowercased() }
    var sortServer: String { MirrorModel.peerName(vault).lowercased() }
    var sortRole: String { MirrorModel.roleText(vault.role).label }
    var sortPending: Int64 { vault.hasMirrorRecord ? vault.pendingChanges : -1 }
    var sortConfirmed: Int64 { vault.hasMirrorRecord ? vault.confirmedAt ?? 0 : -1 }
    var sortLink: String { vault.link.text }

    var searchText: String {
        [vault.displayName, MirrorModel.peerName(vault), vault.role.rawValue, status.label].joined(separator: " ").lowercased()
    }
}

/// The list's empty state: no linked server yet, or none of its vaults mirrored. Asks `peer.list` only to choose.
private struct MirrorsEmptyState: View {
    var queries: NodeQueries

    var body: some View {
        let peers = queries.query(Ws.Peer.List.self, .init(all: true))
        let noLinks = peers.value.map { $0.peers.allSatisfy(\.revoked) } ?? false
        Panel {
            if noLinks {
                EmptyState(MirrorCopy.noLinksTitle, systemImage: "link", message: MirrorCopy.noLinksBody)
            } else {
                EmptyState(MirrorCopy.emptyTitle, systemImage: NodeSection.mirroredVaults.systemImage,
                           message: MirrorCopy.emptyBody)
            }
        }
        .observing(peers)
    }
}

/// A role's small glyph in the vault column: the core owns, a mirror copies.
struct MirrorGlyph: View {
    var role: MirrorRole
    var size: CGFloat = 26

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.44, weight: .medium))
            .foregroundStyle(.accentText)
            .frame(width: size, height: size)
            .background(.accentSoft, in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).strokeBorder(.accentLine, lineWidth: 1)
            }
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch role {
        case .core: "externaldrive.fill"
        case .mirror: "rectangle.on.rectangle"
        case .orphaned: "rectangle.dashed"
        case .starting: "hourglass"
        case .detached: "rectangle.portrait.and.arrow.right"
        case .none, .other: "questionmark"
        }
    }
}

#if DEBUG
#Preview("Mirrored Vaults (preview data)") {
    let model = PreviewSamples.liveModel(selecting: PreviewSamples.nodes[1].id)
    MirroredVaultsView(node: PreviewSamples.nodes[1])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1200, height: 700)
}
#endif
