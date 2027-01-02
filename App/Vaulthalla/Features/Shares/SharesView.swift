import AppKit
import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The node's share links (`share.link.list`): the caller's own across vaults, or every link of one vault the caller
/// may manage, in a sortable table with an inspector. Links are made, changed, replaced and revoked here; the full
/// address is shown once, when a link is made or replaced, because the daemon never returns its token again.
struct SharesView: View {
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.liveQueries(for: node) {
            SharesScreen(node: node, queries: queries)
                .environment(queries)
        } else {
            PlaceholderSection(node: node, section: .shares)
        }
    }
}

/// Which links the table shows: `share.link.list` without a vault answers the caller's own links in every vault;
/// with one, all of that vault's links (needs the vault's share-management permission).
enum ShareScope: Hashable {
    case mine
    case vault(Int64)

    var vaultID: Int64? {
        if case .vault(let id) = self { return id }
        return nil
    }
}

private struct SharesScreen: View {
    var node: Node
    var queries: NodeQueries

    @Environment(AppModel.self) private var model
    @State private var scope = ShareScope.mine
    @State private var selection: String?
    @State private var sortOrder = [KeyPathComparator(\ShareRow.sortCreated, order: .reverse)]
    @State private var filter = ""
    @State private var showsInspector = true
    @State private var creating = false
    @State private var editing: ShareRow?
    @State private var rotating: ShareRow?
    @State private var revoking: ShareRow?
    /// Addresses issued while this screen was open (create, rotate), by link id: the only time they're known.
    @State private var issued: [String: IssuedLink] = [:]
    /// The address just issued, shown above the table until dismissed.
    @State private var fresh: (shareID: String, title: String, link: IssuedLink)?
    @State private var rotate: NodeMutation<Ws.Share.Link.RotateToken>
    @State private var revoke: NodeMutation<Ws.Share.Link.Revoke>

    init(node: Node, queries: NodeQueries) {
        self.node = node
        self.queries = queries
        _rotate = State(initialValue: NodeMutation(Ws.Share.Link.RotateToken.self, on: queries, invalidating: ["share.link"]))
        _revoke = State(initialValue: NodeMutation(Ws.Share.Link.Revoke.self, on: queries, invalidating: ["share.link"]))
    }

    var body: some View {
        let list = queries.query(Ws.Share.Link.List.self, Self.payload(scope))
        let vaults = queries.query(Ws.Storage.Vault.List.self)
        let users = queries.query(Ws.Auth.Users.List.self)
        let policyQuery = queries.query(Ws.Settings.Policy.Get.self)
        let policy = SharingPolicy(policyQuery.value?.policy.sharing)
        let rows = rows(list: list, vaults: vaults, users: users)

        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(eyebrow: node.displayName, title: "Shares", subtitle: NodeSection.shares.summary) {
                let status = model.status(for: node)
                StatusBadge(label: status.label, tone: status.tone, pulse: status.isTransitional)
            }
            .padding([.horizontal, .top], Theme.pagePadding)
            .padding(.bottom, 16)

            VStack(alignment: .leading, spacing: 10) {
                if let notice = policy.notice {
                    HeaderBanner(tone: .warn, systemImage: "link.badge.plus", text: notice)
                }
                if let fresh {
                    IssuedLinkPanel(title: fresh.title, link: fresh.link, node: node, queries: queries) { self.fresh = nil }
                }
                if let error = rotate.error ?? revoke.error {
                    HeaderBanner(error: error)
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, policy.notice != nil || fresh != nil || (rotate.error ?? revoke.error) != nil ? 12 : 0)

            switch list.state {
            case .idle, .loading:
                LoadingPanel(subject: "share links")
                    .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .failed(let error):
                ProblemPanel(problem: QueryProblem(error), node: node, subject: subject) {
                    Task { await list.refresh() }
                }
                .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .loaded(let value, let at):
                StaleBanner(node: node, updatedAt: at, refreshError: list.refreshError, connected: queries.reach == .answers)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 12)
                if value.shares.isEmpty {
                    Panel {
                        EmptyState(emptyTitle, systemImage: "link", message: emptyMessage) {
                            if policy.enabled {
                                Button("New Share Link…") { creating = true }
                            }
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
        // While somebody downloads, how far they are.
        .task(id: rows.contains(where: \.isDownloading)) {
            while rows.contains(where: \.isDownloading), (try? await Task.sleep(for: .seconds(5))) != nil { await list.refresh() }
        }
        .observing(vaults)
        .observing(users)
        .observing(policyQuery)
        .toolbarFilter($filter, prompt: "Filter Links")
        .tableInspector(isShown: $showsInspector, subject: rows.first { $0.id == selection }?.id) {
            inspector(rows: rows)
        }
        .toolbar { toolbar(vaults: vaults.value?.vaults ?? [], policy: policy) }
        .vaulthallaSheet(isPresented: $creating) {
            ShareLinkSheet(node: node, queries: queries, purpose: .new(nil, vaultID: scope.vaultID)) { share, link in
                issued[share.id] = link
                fresh = (share.id, ShareRow.title(of: share), link)
                selection = share.id
            }
        }
        .vaulthallaSheet(item: $editing) { row in
            ShareLinkSheet(node: node, queries: queries, purpose: .change(row)) { share, link in
                issued[share.id] = link
                fresh = (share.id, ShareRow.title(of: share), link)
            }
        }
        .confirmationDialog("Replace this link?", isPresented: present($rotating), titleVisibility: .visible,
                            presenting: rotating) { row in
            Button("Replace Link") { Task { await rotateLink(row) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The old link stops working at once, also for people who have it open. You get a new one to send; everything else stays as it is.")
        }
        .confirmationDialog("Revoke this link?", isPresented: present($revoking), titleVisibility: .visible,
                            presenting: revoking) { row in
            Button("Revoke", role: .destructive) { Task { await revokeLink(row) } }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("“\(row.title)” stops working for everyone, permanently. Its sessions end on their next request.")
        }
        .serverConfirmation(rotate, title: "Replace the link?", confirmLabel: "Replace")
        .serverConfirmation(revoke, title: "Revoke the link?", confirmLabel: "Revoke", role: .destructive)
        .onChange(of: scope) { selection = nil }
        .answersPalette { target in
            switch target {
            case .run(.newShare(node.id)): creating = true
            case .share(node.id, let id):
                (scope, filter) = (.mine, "")
                // After the scope's own change, which clears it.
                Task { (selection, showsInspector) = (id, true) }
            default: return false
            }
            return true
        }
        #if DEBUG
        .task { await debugHooks() }
        #endif
    }

    private var subject: String {
        scope == .mine ? "your share links" : "this vault's share links"
    }

    private var emptyTitle: String {
        scope == .mine ? "You haven't created any share links on \(node.displayName)" : "No share links in this vault"
    }

    private var emptyMessage: String {
        scope == .mine
            ? "Links you create appear here. Pick a vault in the toolbar to see every link in it, when your role may manage its shares."
            : "Links anyone created in this vault appear here."
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private func toolbar(vaults: [WsModel.Vault], policy: SharingPolicy) -> some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Picker("Show", selection: $scope) {
                Text("Links I Created").tag(ShareScope.mine)
                if !vaults.isEmpty {
                    Divider()
                    ForEach(vaults.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, id: \.id) { vault in
                        Text(vault.name).tag(ShareScope.vault(vault.id))
                    }
                }
            }
            .pickerStyle(.menu)
            .help("Your own links in every vault, or all links of one vault")
        }
        ToolbarItem(placement: .primaryAction) {
            Button("New Share Link…", systemImage: "plus") { creating = true }
                .labelStyle(.titleAndIcon)
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(policy.loaded && policy.modes.isEmpty)
                .help(policy.loaded && policy.modes.isEmpty ? "Sharing is turned off on this node" : "Share a file or folder (⌥⌘N)")
        }
        ToolbarItem(placement: .primaryAction) {
            InspectorButton(isShown: $showsInspector, hasSubject: selection != nil)
        }
    }

    // MARK: Table

    private func table(_ rows: [ShareRow]) -> some View {
        FittedColumns { (columns: Set<ShareColumn>) in
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Link", value: \.sortTitle) { row in
                    HStack(spacing: 10) {
                        ShareGlyph(isDirectory: row.isDirectory, state: row.state)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.title)
                                .foregroundStyle(row.state == .revoked ? Color.fgSubtle : Color.fg)
                                .lineLimit(3)
                                .help(row.title)
                            // Both of its ends; all of it is in the row's details.
                            Text(row.share.rootPath)
                                .font(.secondaryCode)
                                .foregroundStyle(.fgSubtle)
                                .truncationMode(.middle)
                                .lineLimit(1)
                                .help(row.share.rootPath)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .sized(ShareColumn.link)

                TableColumn("Vault", value: \.sortVault) { row in
                    Text(row.vaultName)
                        .foregroundStyle(.fgMuted)
                        .lineLimit(3)
                        .help(row.vaultName)
                }
                .sized(ShareColumn.vault)

                TableColumn("What They Get", value: \.sortKind) { row in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.kindTitle)
                            .foregroundStyle(.fgMuted)
                        Text(row.accessTitle)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                    }
                    .lineLimit(2)
                    .help("\(row.accessTitle). Allows \(row.operations).")
                }
                .sized(ShareColumn.gives)

                TableColumn("State", value: \.sortState) { row in
                    HStack(spacing: 6) {
                        StatusSymbol(tone: row.trouble == nil ? row.state.tone : .warn)
                        VStack(alignment: .leading, spacing: 1) {
                            // "Stopped by" and the server's name take two lines and more.
                            Text(row.trouble ?? row.state.label)
                                .foregroundStyle(.fgMuted)
                                .lineLimit(4)
                            if !columns.contains(.expires), let expires = ShareDate.short(row.share.expiresAt) {
                                Text(row.state == .active ? "until \(expires)" : expires)
                                    .foregroundStyle(.fgSubtle)
                                    .monospacedDigit()
                                    .lineLimit(2)
                            }
                        }
                    }
                    .help(row.trouble == nil ? "" : row.share.through?.message ?? "")
                }
                .sized(ShareColumn.state)

                if columns.contains(.expires) {
                    TableColumn("Expires", value: \.sortExpires) { row in
                        Text(ShareDate.short(row.share.expiresAt) ?? "Never")
                            .foregroundStyle(row.share.expiresAt == nil ? Color.fgFaint : Color.fgMuted)
                            .monospacedDigit()
                    }
                    .sized(ShareColumn.expires)
                }

                if columns.contains(.downloads) {
                    TableColumn("Downloads", value: \.sortDownloads) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.downloads)
                                .foregroundStyle(row.downloadsAtLimit ? StatusTone.warn.color : Color.fgMuted)
                                .monospacedDigit()
                            if row.refused != nil {
                                Text("Refused: no room")
                                    .font(.secondaryText)
                                    .toned(.warn)
                            } else if let latest = row.share.transfers?.latest {
                                Text(ShareTransferText.brief(latest))
                                    .font(.secondaryText)
                                    .foregroundStyle(latest.tone.color)
                                    .monospacedDigit()
                            }
                        }
                        .lineLimit(2)
                        .help(row.refused.map { "\(ShareQuotaText.title($0, server: row.serverName)). \(ShareQuotaText.text($0))" }
                              ?? (row.downloadsAtLimit ? "The download limit is reached: further downloads are refused."
                                  : ShareTransferText.line(row.share.transfers) ?? ""))
                    }
                    .sized(ShareColumn.downloads)
                }

                if columns.contains(.lastAccess) {
                    TableColumn("Last Access", value: \.sortLastAccess) { row in
                        Text(Format.date(iso: row.share.lastAccessedAt).map { Format.relative($0) } ?? "Never")
                            .foregroundStyle(row.share.lastAccessedAt == nil ? Color.fgFaint : Color.fgMuted)
                    }
                    .sized(ShareColumn.lastAccess)
                }

                if columns.contains(.created) {
                    TableColumn("Created", value: \.sortCreated) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ShareDate.short(row.share.createdAt) ?? row.share.createdAt)
                                .foregroundStyle(.fgMuted)
                                .monospacedDigit()
                            Text(row.creatorName)
                                .font(.secondaryText)
                                .foregroundStyle(.fgSubtle)
                        }
                        .lineLimit(1)
                    }
                    .sized(ShareColumn.created)
                }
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
                selection = ids.first
                showsInspector = true
            }
            .onDeleteCommand {
                if let selection, let row = rows.first(where: { $0.id == selection }), row.state != .revoked {
                    revoking = row
                }
            }
        }
    }

    @ViewBuilder
    private func rowMenu(_ row: ShareRow) -> some View {
        Button("Copy Link") { copy(issued[row.id]) }
            .disabled(issued[row.id] == nil)
        Button("Copy Path") { ShareClipboard.copy(row.share.rootPath) }
        if row.state != .revoked {
            Divider()
            Button("Change…") { editing = row }
            Button("Replace Link…") { rotating = row }
            Divider()
            Button("Revoke…", role: .destructive) { revoking = row }
        }
    }

    // MARK: Inspector

    @ViewBuilder
    private func inspector(rows: [ShareRow]) -> some View {
        if let selection, let row = rows.first(where: { $0.id == selection }) {
            ShareInspector(
                row: row, node: node, queries: queries, link: issued[row.id], updaterName: { userName($0) },
                onCopy: { copy(issued[row.id]) }, onEdit: { editing = row },
                onRotate: { rotating = row }, onRevoke: { revoking = row })
                .id(row.id)
        } else {
            EmptyState("No link selected", systemImage: "sidebar.trailing",
                       message: "Select a link to see what it shares, its limits and how it has been used.")
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: Actions

    private func rotateLink(_ row: ShareRow) async {
        revoke.reset()
        guard let response = await rotate.run(.init(id: row.id)) else { return }
        let link = await queries.issuedLink(response, on: node.id)
        issued[row.id] = link
        fresh = (row.id, ShareRow.title(of: response.share), link)
    }

    private func revokeLink(_ row: ShareRow) async {
        rotate.reset()
        guard await revoke.run(.init(id: row.id)) != nil else { return }
        issued[row.id] = nil
        if fresh?.shareID == row.id { fresh = nil }
    }

    private func copy(_ link: IssuedLink?) {
        guard let link else { return }
        ShareClipboard.copy(link.text)
    }

    private func present(_ item: Binding<ShareRow?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    // MARK: Rows

    private static func payload(_ scope: ShareScope) -> Ws.Share.Link.List.Payload {
        .init(vaultID: scope.vaultID.map { .value($0) }, limit: .value(500))
    }

    private func userName(_ id: Int64) -> String {
        let users = queries.query(Ws.Auth.Users.List.self).value?.users ?? []
        return users.first { $0.id == id }?.displayName ?? "User #\(id)"
    }

    private func rows(list: NodeQuery<Ws.Share.Link.List>, vaults: NodeQuery<Ws.Storage.Vault.List>,
                      users: NodeQuery<Ws.Auth.Users.List>) -> [ShareRow] {
        let vaultNames = Dictionary((vaults.value?.vaults ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let userNames = Dictionary((users.value?.users ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let now = Date.now
        return (list.value?.shares ?? [])
            .map { share in
                ShareRow(share: share, vaultName: vaultNames[share.vaultID] ?? "Vault #\(share.vaultID)",
                         creatorName: userNames[share.createdBy] ?? "User #\(share.createdBy)",
                         state: ShareState(share, now: now))
            }
            .filter { needle.isEmpty || $0.searchText.contains(needle) }
            .sorted(using: sortOrder)
    }

    #if DEBUG
    /// `-VHDebugShare <id>` selects a link; `-VHDebugShareSheet create|edit|issued` opens a sheet or shows the
    /// one-time link panel for it (DebugSnapshot).
    private func debugHooks() async {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: "VHDebugShare") { selection = id }
        switch defaults.string(forKey: "VHDebugShareSheet") {
        case "create":
            creating = true
        case "edit", "issued":
            let list = queries.query(Ws.Share.Link.List.self, Self.payload(scope))
            while list.value == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            guard let share = list.value?.shares.first(where: { $0.id == selection }) ?? list.value?.shares.first
            else { return }
            let vaults = queries.query(Ws.Storage.Vault.List.self)
            while vaults.value == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            let vaultName = vaults.value?.vaults.first { $0.id == share.vaultID }?.name ?? ""
            let row = ShareRow(share: share, vaultName: vaultName, creatorName: "", state: ShareState(share))
            if defaults.string(forKey: "VHDebugShareSheet") == "edit" {
                editing = row
            } else {
                var link = IssuedLink(path: "/download/link?t=preview-token-not-real", origin: "https://files.example.com")
                link.sees = ShareGives.download.whatTheySee(named: false, isDirectory: row.isDirectory)
                issued[share.id] = link
                fresh = (share.id, row.title, link)
            }
        default:
            break
        }
    }
    #endif
}

extension ShareRow {
    static func title(of share: WsModel.ShareLink) -> String {
        ShareRow(share: share, vaultName: "", creatorName: "", state: .active).title
    }
}

extension NodeQueries {
    func issuedLink(_ made: Ws.Share.Link.Create.Response, on node: NodeID) async -> IssuedLink {
        var link = await issuedLink(made.share, token: made.publicToken, origin: made.origin, path: made.urlPath,
                                    pagePath: made.publicURLPath, on: node)
        link.warnings = made.warnings ?? []
        return link
    }

    /// nil when the change left the link where it was, so the one people have goes on working.
    func issuedLink(_ changed: Ws.Share.Link.Update.Response, on node: NodeID) async -> IssuedLink? {
        guard let token = changed.publicToken, let pagePath = changed.publicURLPath else { return nil }
        return await issuedLink(changed.share, token: token, origin: changed.origin?.wrapped, path: changed.urlPath,
                                pagePath: pagePath, on: node)
    }

    func issuedLink(_ replaced: Ws.Share.Link.RotateToken.Response, on node: NodeID) async -> IssuedLink {
        await issuedLink(replaced.share, token: replaced.publicToken, origin: replaced.origin, path: replaced.urlPath,
                         pagePath: replaced.publicURLPath, on: node)
    }

    /// `path` and `origin`: what the node says to send. An older one gives only the path of the link's page.
    private func issuedLink(_ share: WsModel.ShareLink, token: String, origin: String?, path: String?, pagePath: String,
                            on node: NodeID) async -> IssuedLink {
        let console: String? = if let origin { origin } else { await consoleOrigin(of: node) }
        let gives = ShareGives(rawValue: share.linkType)
        let named = share.accessMode == WsModel.ShareLink.AccessMode.emailValidated
        var link = IssuedLink(path: path ?? pagePath, origin: console)
        if path == nil, gives == .download, !named {
            // The file itself, unless that node is too old to send it without a page.
            let direct = IssuedLink(path: DirectDownloadLink.path(token: token), origin: console)
            if let url = direct.url, await DirectDownloadLink.check(url) == .works { link = direct }
        }
        link.sees = gives?.whatTheySee(named: named, isDirectory: share.targetType == WsModel.ShareLink.TargetType.directory) ?? ""
        link.through = .init(share.through)
        return link
    }

    /// Where the node's web console is: as the node says it, as its email settings have it (`email.base_url`, which only
    /// super admins may read), or as somebody typed it here.
    private func consoleOrigin(of node: NodeID) async -> String? {
        if let url = nodeProtocol?.consoleURL { return url.absoluteString }
        let settings = query(Ws.Settings.Get.self)
        await settings.refreshIfStale()
        let known = settings.value?.settings.email.baseURL
        return IssuedLink.url(path: "/", origin: known) == nil ? DirectDownloadLink.savedOrigin(node: node.rawValue) : known
    }
}

/// "Oct 24", with the year only when it isn't this year: table cells stay narrow.
enum ShareDate {
    static func short(_ iso: String?) -> String? {
        guard let date = Format.date(iso: iso) else { return iso }
        let sameYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
    }
}

enum ShareClipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A link that was just made or replaced: its address, shown once, and what people get with it.
struct IssuedLinkPanel: View {
    var title: String
    var link: IssuedLink
    var node: Node
    /// Asks the node whether the address works; nil: that was said already.
    var queries: NodeQueries?
    var onDismiss: (() -> Void)?

    @State private var copied = false
    /// Typed here because nothing says where the node's web console is.
    @State private var origin: String?
    @State private var refused: String?

    private var url: URL? { link.url ?? IssuedLink.url(path: link.path, origin: origin) }
    private var text: String { url?.absoluteString ?? link.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .foregroundStyle(.accentText)
                Text("The link to “\(title)” is ready. Copy it now")
                    .font(.bodyText.weight(.semibold))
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
                Text(text)
                    .font(.secondaryCode)
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(.line)
                    }
                Button {
                    ShareClipboard.copy(text)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
            }
            // No `fixedSize` here: wrapping text that sizes itself above the table loops AppKit's constraint pass.
            if !link.sees.isEmpty {
                Text("When somebody opens it: \(link.sees)")
                    .font(.secondaryText)
                    .foregroundStyle(.fgMuted)
            }
            ForEach(link.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.secondaryText)
                    .foregroundStyle(StatusTone.warn.color)
            }
            if let queries, ShareLinkDraft.Abilities(queries.nodeProtocol).addresses {
                ShareAddressCheck(place: link.through, queries: queries)
            }
            HStack(spacing: 12) {
                if let url {
                    Link("Open It as They Do", destination: url)
                } else {
                    Button("Add the Node’s Web Address…") { Task { await askForAddress() } }
                        .buttonStyle(.link)
                }
                Text(refused ?? footnote)
                    .foregroundStyle(refused == nil ? Color.fgSubtle : StatusTone.warn.color)
            }
            .font(.secondaryText)
        }
        .padding(12)
        .background(.accentSoft, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(.accentLine)
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.6))
            copied = false
        }
    }

    private var footnote: String {
        url == nil ? "This is only the end of the link: \(node.displayName) doesn’t say its web address."
            : "It is only shown once. “Replace Link…” makes a new one later."
    }

    private func askForAddress() async {
        guard let typed = await WebAddressPrompt.ask(nodeName: node.displayName) else { return }
        guard let found = DirectDownloadLink.origin(typed: typed) else {
            refused = "“\(typed)” isn’t a web address."
            return
        }
        refused = nil
        origin = found
        DirectDownloadLink.saveOrigin(found, node: node.id.rawValue)
    }
}

/// A one-line-or-more notice above a table. Unlike `Callout` it doesn't fix its own height: on a page that doesn't
/// scroll, self-sizing wrapped text above a `Table` sends AppKit's constraint pass into a loop that traps.
struct HeaderBanner: View {
    var tone: StatusTone
    /// Another symbol than the tone's own, when it says more.
    var systemImage: String?
    var text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage ?? tone.symbol)
                .foregroundStyle(tone.color)
            Text(text)
                .font(.bodyText)
                .foregroundStyle(.fg)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(tone.soft, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(tone.line, lineWidth: 1)
        }
    }
}

extension HeaderBanner {
    /// A mutation's failure, worded like `MutationError`.
    init(error: WsError) {
        switch QueryProblem(error) {
        case .noAnswerYet:
            self.init(tone: .info, systemImage: "hourglass",
                      text: "No answer yet. The node may still be working on it; check before trying again.")
        case .offline:
            self.init(tone: .info, systemImage: "bolt.horizontal.circle", text: "Not connected to the node. Nothing was changed.")
        case .denied(let message):
            self.init(tone: .warn, systemImage: "lock", text: "Not allowed: \(message)")
        default:
            self.init(tone: .danger, text: error.message)
        }
    }
}

/// A file or folder glyph, dimmed for a link that no longer works.
struct ShareGlyph: View {
    var isDirectory: Bool
    var state: ShareState
    var size: CGFloat = 26

    var body: some View {
        let live = state == .active
        Image(systemName: isDirectory ? "folder" : "doc")
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(live ? Color.accentText : Color.fgSubtle)
            .frame(width: size, height: size)
            .background(live ? Color.accentSoft : Color.surface2,
                        in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .strokeBorder(live ? Color.accentLine : Color.line, lineWidth: 1)
            }
    }
}

#if DEBUG
#Preview("Shares (preview data)") {
    let model = PreviewSamples.liveModel()
    SharesView(node: PreviewSamples.nodes[1])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1200, height: 640)
}

#Preview("No links (preview data)") {
    let model = PreviewSamples.liveModel()
    SharesView(node: PreviewSamples.nodes[3])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 900, height: 520)
}
#endif
