import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The node's vaults (`storage.vault.list`) in a sortable table, with usage and backend status from
/// `stats.system.storage` when this account may read it, and an inspector for the selected vault.
struct VaultsView: View {
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.liveQueries(for: node) {
            Group {
                if let page = model.vaultPage, page.node == node.id {
                    VaultPage(node: node, queries: queries, focus: page).id(page.vaultID)
                } else {
                    VaultsScreen(node: node, queries: queries)
                }
            }
            .environment(queries)
            .transition(.opacity)
        } else {
            PlaceholderSection(node: node, section: .vaults)
        }
    }
}

private struct VaultsScreen: View {
    var node: Node
    var queries: NodeQueries

    @Environment(AppModel.self) private var model
    @State private var selection: Int64?
    @State private var sortOrder = [KeyPathComparator(\VaultRow.sortName)]
    @State private var filter = ""
    @State private var showsInspector = true
    @State private var configuring: Configuring?
    @State private var deleting: VaultRow?
    @State private var creating = false
    @State private var showsIdentityChecks = false

    var body: some View {
        let list = queries.query(Ws.Storage.Vault.List.self)
        let storage = queries.query(Ws.Stats.System.Storage.self)
        // Owners' accounts, for which server each belongs to (a mirrored vault's owner is the other server's).
        let users = queries.query(Ws.Auth.Users.List.self)
        let rows = rows(list: list, storage: storage, users: users)
        let finderChoices = VaultChoices(queries: queries)
        let finderEligible = Set(finderChoices.openable.map(\.id))
        let firstVault = list.value?.vaults.isEmpty == true

        VStack(alignment: .leading, spacing: 0) {
            ArtHeader(height: 132) {
                SectionHeader(eyebrow: node.displayName, title: "Vaults", subtitle: NodeSection.vaults.summary) {
                    let status = model.status(for: node)
                    StatusBadge(label: status.label, tone: status.tone, pulse: status.isTransitional).onArt()
                }
            } backdrop: {
                NodeArt(node: node)
            }
            .padding(.bottom, 16)

            switch list.state {
            case .idle, .loading:
                LoadingPanel(subject: "vaults")
                    .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .failed(let error):
                ProblemPanel(problem: QueryProblem(error), node: node, subject: "vaults") {
                    Task { await list.refresh() }
                }
                .padding(.horizontal, Theme.pagePadding)
                Spacer(minLength: 0)
            case .loaded(let value, let at):
                StaleBanner(node: node, updatedAt: at, refreshError: list.refreshError, connected: queries.reach == .answers)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 12)
                if value.vaults.isEmpty {
                    Panel {
                        EmptyState(
                            "No vaults you can manage on \(node.displayName)",
                            systemImage: "lock.rectangle.stack",
                            message: "The node lists the vaults the account this Mac acts for may manage. Vaults it owns can be missing when its role's vault policy doesn't cover them."
                        )
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    Spacer(minLength: 0)
                } else {
                    table(rows, finderEligible: finderEligible)
                        .pageTable()
                        .fillsRemainingHeight()
                }
            }
        }
        .observing(list)
        .observing(storage, polling: .seconds(30))
        .observing(users)
        .task(id: finderChoices.observation) { await finderChoices.observe() }
        .task {
            if model.sessions != nil { await model.finderVaults.refresh() }
        }
        .toolbarFilter($filter, prompt: "Filter Vaults")
        // Nothing to inspect without vaults.
        .tableInspector(isShown: $showsInspector, subject: rows.first { $0.id == selection }?.id) {
            inspector(rows: rows, finderEligible: finderEligible)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Vault", systemImage: "plus") { creating = true }
                    .labelStyle(.titleAndIcon)
                    .help("Create a vault (⇧⌘N)")
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            if queries.supports(capability: .identityCheck) == .yes
                || list.value?.vaults.contains(where: { $0.identityCheck != nil }) == true {
                ToolbarItem(placement: .primaryAction) {
                    Button("Identity Checks", systemImage: "lock.shield") { showsIdentityChecks = true }
                        .help("This Mac's identity check on \(node.displayName), and the node-wide setting")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                InspectorButton(isShown: $showsInspector, hasSubject: selection != nil)
            }
        }
        .vaulthallaSheet(isPresented: $showsIdentityChecks) {
            NodeIdentitySheet(node: node, queries: queries)
                .environment(queries)
        }
        .newVaultSheet(isPresented: $creating, node: node, queries: queries) {
            selection = $0.id
            if firstVault { showsInspector = true }
        }
        .vaulthallaSheet(item: $configuring) { opened in
            VaultSettingsSheet(vault: opened.row.vault, node: node, queries: queries, tab: opened.tab,
                               addsBucket: opened.addsBucket)
        }
        .vaulthallaSheet(item: $deleting) { row in
            DeleteVaultSheet(vault: row.vault, node: node, queries: queries) {
                if selection == row.id { selection = nil }
            }
        }
        .finderRemovalFlow()
        .answersPalette { target in
            guard target == .run(.newVault(node.id)) else { return false }
            creating = true
            return true
        }
        .task(id: model.vaultToShow) {
            guard let vault = model.vaultToShow else { return }
            model.vaultToShow = nil
            (selection, showsInspector) = (vault, true)
        }
        #if DEBUG
        .task { await selectDebugVault() }
        #endif
    }

    /// The vault whose settings are open, and on which tab they opened.
    private struct Configuring: Identifiable {
        var row: VaultRow
        var tab = VaultSettingsSheet.Tab.general
        /// To give a local vault its first bucket.
        var addsBucket = false
        var id: Int64 { row.id }
    }

    // MARK: Table

    private func table(_ rows: [VaultRow], finderEligible: Set<Int64>) -> some View {
        FittedColumns { (columns: Set<VaultColumn>) in
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.sortName) { row in
                    HStack(spacing: 10) {
                        VaultGlyph(isS3: row.isS3)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.vault.name)
                                .foregroundStyle(.fg)
                                .lineLimit(3)
                            if !row.vault.description.isEmpty {
                                Text(row.vault.description)
                                    .font(.secondaryText)
                                    .foregroundStyle(.fgSubtle)
                                    .lineLimit(4)
                                    .help(row.vault.description)
                            }
                            if !columns.contains(.storage), row.isS3, let buckets = row.vault.bucketsText {
                                Self.buckets(buckets)
                            }
                        }
                        let lock = model.identityChecks.lockState(row.vault.identityCheck, on: node.id)
                        if lock.isProtected {
                            Spacer(minLength: 4)
                            VaultLockBadge(state: lock, compact: true)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .sized(VaultColumn.name)

                if columns.contains(.storage) {
                    TableColumn("Storage", value: \.storageLabel) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.storageLabel)
                                .foregroundStyle(.fgMuted)
                            if row.isS3, let buckets = row.vault.bucketsText {
                                Self.buckets(buckets)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    .sized(VaultColumn.storage)
                }

                if columns.contains(.owner) {
                    TableColumn("Owner", value: \.ownerName) { row in
                        // The name over its server: side by side, the pill pushed the name out of a narrow column.
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.ownerName)
                                .foregroundStyle(row.vault.ownerID == 0 ? Color.fgFaint : Color.fgMuted)
                                .lineLimit(3)
                            if let owner = row.owner {
                                AccountHomePill(home: owner.home, model: model, nodeName: node.displayName, truncates: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipped()
                    }
                    .sized(VaultColumn.owner)
                }

                TableColumn("Usage", value: \.usageSort) { row in
                    UsageCell(used: row.usedBytes, quota: row.vault.quota)
                }
                .sized(VaultColumn.usage)

                TableColumn("Status", value: \.statusText) { row in
                    HStack(spacing: 6) {
                        StatusSymbol(tone: row.statusTone)
                        Text(row.statusText)
                            .foregroundStyle(.fgMuted)
                            .lineLimit(2)
                    }
                }
                .sized(VaultColumn.status)

                // A mark per state (its words in the tooltip and for VoiceOver); the actions are in the inspector and the
                // row's context menu.
                TableColumn("Finder") { row in
                    VaultFinderMark(node: node, vaultID: row.id, finder: model.finderVaults)
                        .frame(maxWidth: .infinity)
                }
                .sized(VaultColumn.finder)

                if columns.contains(.created) {
                    TableColumn("Created", value: \.vault.createdAt) { row in
                        Text(Format.day(iso: row.vault.createdAt) ?? row.vault.createdAt)
                            .foregroundStyle(.fgSubtle)
                            .monospacedDigit()
                    }
                    .sized(VaultColumn.created)
                }
            }
            .font(.secondaryText)
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .vaulthallaSelection(selection)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: Int64.self) { ids in
                if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                    Button("Open") { model.openVaultPage(row.id, on: node.id) }
                    Button("Vault Settings…") { configuring = Configuring(row: row) }
                    if row.vault.type == WsModel.Vault.TypeValue.local, queries.attachesBuckets {
                        Button("Storage…") { configuring = Configuring(row: row, tab: .storage) }
                    }
                    if let target = VaultFinderTarget(node: node, vaultID: row.id, name: row.vault.name,
                                                      canAdd: queries.isConnected && finderEligible.contains(row.id)) {
                        Divider()
                        VaultFinderMenuItems(target: target)
                        Divider()
                    }
                    if model.identityChecks.lockState(row.vault.identityCheck, on: node.id).isProtected {
                        if model.identityChecks.lockState(row.vault.identityCheck, on: node.id).isLocked {
                            Button("Unlock…") { Task { await model.identityChecks.verify(on: node.id, vaultID: row.id) } }
                        } else {
                            Button("Lock Now") { model.identityChecks.lockNow(on: node.id) }
                        }
                    }
                    if let page = queries.nodeProtocol?.vaultPage(row.id) {
                        Button("Open in Web Console") { NSWorkspace.shared.open(page) }
                    }
                    Divider()
                    Button("Delete…", role: .destructive) { deleting = row }
                }
            } primaryAction: { ids in
                if let id = ids.first { model.openVaultPage(id, on: node.id) }
            }
        }
    }

    /// Every bucket by its whole name, each on a line of its own.
    private static func buckets(_ names: String) -> some View {
        Text(names.replacing(", ", with: "\n"))
            .font(.secondaryCode)
            .foregroundStyle(.fgSubtle)
            .lineLimit(6)
            .help(names)
    }

    // MARK: Inspector

    @ViewBuilder
    private func inspector(rows: [VaultRow], finderEligible: Set<Int64>) -> some View {
        if let selection, let row = rows.first(where: { $0.id == selection }) {
            VaultInspector(row: row, node: node, queries: queries,
                           canShowInFinder: queries.isConnected && finderEligible.contains(row.id),
                           onOpen: { model.openVaultPage(row.id, on: node.id) },
                           onSettings: { configuring = Configuring(row: row) },
                           onBuckets: { configuring = Configuring(row: row, tab: .storage, addsBucket: $0) },
                           onDelete: { deleting = row })
                .id(row.id)
        } else {
            EmptyState("No vault selected", systemImage: "sidebar.trailing",
                       message: "Select a vault to see its usage, sync policy, recovery and key.")
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: Rows

    private func rows(list: NodeQuery<Ws.Storage.Vault.List>, storage: NodeQuery<Ws.Stats.System.Storage>,
                      users: NodeQuery<Ws.Auth.Users.List>) -> [VaultRow] {
        let backends = Dictionary((storage.value?.stats.vaults ?? []).map { ($0.vaultID, $0) },
                                  uniquingKeysWith: { first, _ in first })
        let accounts = Dictionary((users.value?.users ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return (list.value?.vaults ?? [])
            .map { VaultRow(vault: $0, backend: backends[$0.id], owner: accounts[$0.ownerID]) }
            .filter { needle.isEmpty || $0.searchText.contains(needle) }
            .sorted(using: sortOrder)
    }

    #if DEBUG
    /// `-VHDebugVault <id>` selects a vault; `-VHDebugDeleteVault YES` then opens its delete sheet, `-VHDebugBuckets
    /// <scene>` its settings on the buckets, `-VHDebugServerSpace <scene>` on the server's disk, `-VHDebugVaultTrash YES` on its
    /// trash (DebugSnapshot).
    private func selectDebugVault() async {
        if UserDefaults.standard.string(forKey: "VHDebugIdentity") == "node" { showsIdentityChecks = true }
        let id = Int64(UserDefaults.standard.integer(forKey: "VHDebugVault"))
        guard id > 0 else { return }
        selection = id
        let deletes = UserDefaults.standard.bool(forKey: "VHDebugDeleteVault")
        let space = UserDefaults.standard.string(forKey: "VHDebugServerSpace") != nil
        let trash = UserDefaults.standard.bool(forKey: "VHDebugVaultTrash")
        guard deletes || space || trash || UserDefaults.standard.string(forKey: "VHDebugBuckets") != nil else { return }
        let list = queries.query(Ws.Storage.Vault.List.self)
        while list.value == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        if let vault = list.value?.vaults.first(where: { $0.id == id }) {
            let row = VaultRow(vault: vault, backend: nil, owner: nil)
            if deletes { deleting = row } else { configuring = Configuring(row: row, tab: space ? .space : trash ? .trash : .storage) }
        }
    }
    #endif
}

/// One row of the vault table: the list row plus its backend figures and its owner's account when the account may
/// read them.
nonisolated struct VaultRow: Identifiable {
    var vault: WsModel.Vault
    var backend: WsModel.StorageVaultBackendStats?
    /// The owner's account (`auth.users.list`), which says whether it is another server's person.
    var owner: WsModel.UserSummary?

    var id: Int64 { vault.id }
    var sortName: String { vault.name.lowercased() }
    var isS3: Bool { vault.type == WsModel.Vault.TypeValue.s3 }

    var storageLabel: String {
        switch vault.type {
        case WsModel.Vault.TypeValue.s3: vault.hasSeveralBuckets ? "S3 · \(vault.bucketNames.count) buckets" : "S3"
        case WsModel.Vault.TypeValue.local: "Local"
        default: Format.words(vault.type)
        }
    }

    var ownerName: String {
        if let owner { return owner.displayName }
        if let owner = vault.owner, !owner.isEmpty { return AccountNames.display(owner, homeNode: nil) }
        return vault.ownerID == 0 ? "No owner" : "User #\(vault.ownerID)"
    }

    var usedBytes: Int64? { backend?.vaultSizeBytes }
    /// Unknown usage sorts below every known size.
    var usageSort: Int64 { usedBytes ?? -1 }

    /// The backend's own status word; "Active" (never green) when it isn't readable.
    var statusText: String {
        guard vault.isActive else { return "Inactive" }
        return backend.map { Format.words($0.backendStatus) } ?? "Active"
    }

    var statusTone: StatusTone {
        guard vault.isActive, let backend else { return .unknown }
        return StatusTone(severity: backend.backendStatus)
    }

    var searchText: String {
        [vault.name, vault.description, vault.slug, vault.bucketsText ?? "", storageLabel, ownerName, owner?.homeNodeName ?? "",
         vault.identityCheck?.required == true ? "protected identity check" : ""]
            .joined(separator: " ").lowercased()
    }
}

struct VaultGlyph: View {
    var isS3: Bool
    var size: CGFloat = 26

    var body: some View {
        Image(systemName: isS3 ? "cloud" : "externaldrive")
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(.accentText)
            .frame(width: size, height: size)
            .background(.accentSoft, in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).strokeBorder(.accentLine, lineWidth: 1)
            }
    }
}

/// Used space against the quota: "1.2 GB of 50 GB" with a bar, or "1.2 GB" when unlimited.
struct UsageCell: View {
    var used: Int64?
    var quota: Int64

    var body: some View {
        if let used {
            VStack(alignment: .leading, spacing: 3) {
                Text(quota > 0 ? "\(Format.bytes(used)) of \(Format.bytes(quota))" : Format.bytes(used))
                    .foregroundStyle(.fgMuted)
                    .monospacedDigit()
                    .lineLimit(1)
                if quota > 0 {
                    let fraction = min(Double(used) / Double(quota), 1)
                    Capsule()
                        .fill(.surface3)
                        .frame(height: 3)
                        .overlay(alignment: .leading) {
                            GeometryReader { proxy in
                                Capsule()
                                    .fill(fraction >= 0.9 ? StatusTone.warn.color : Color.accentFill)
                                    .frame(width: proxy.size.width * fraction)
                            }
                        }
                }
            }
        } else {
            Text("not available")
                .foregroundStyle(.fgFaint)
                .help("Usage needs the node's stats permission (admin.stats.view).")
        }
    }
}

#if DEBUG
#Preview("Vaults (preview data)") {
    let model = PreviewSamples.liveModel()
    VaultsView(node: PreviewSamples.nodes[1])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1100, height: 640)
}

#Preview("Nothing to manage (preview data)") {
    let model = PreviewSamples.liveModel()
    VaultsView(node: PreviewSamples.nodes[3])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 900, height: 520)
}
#endif
