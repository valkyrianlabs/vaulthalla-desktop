import AppKit
import OSLog
import SwiftUI
import UniformTypeIdentifiers
import VHContract
import VHCore
import VHFinder
import VHNodes
import VHPreview
import VHTransport

/// An upload that waits for the person's answer (``ReplaceSheet``).
private struct UploadRequest: Identifiable {
    let id = UUID()
    var question: ReplaceQuestion
    var vaultID: Int64
    var folder: VaultPath
    var folderName: String
}

/// Files: a Mac file browser over the node's vaults. Listings and changes go over ws (`fs.*`); bytes go over the
/// device listener's HTTP lanes (downloads, uploads, thumbnails, Quick Look copies), never ws.
struct FilesView: View {
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.liveQueries(for: node) {
            FilesScreen(node: node, queries: Self.queries(for: node, live: queries, model: model),
                        workspace: FilesWorkspaces.workspace(for: node, model: model))
                .environment(Self.queries(for: node, live: queries, model: model))
        } else {
            NodePage(node: node, section: .files) {
                // The panel offers Retry Connection while the node is connecting or offline.
                NodeUnavailablePanel(node: node, section: .files)
                Button("Back to All Nodes") { model.showAllNodes() }
            }
        }
    }

    private static func queries(for node: Node, live: NodeQueries, model: AppModel) -> NodeQueries {
        #if DEBUG
        // PREVIEW DATA (no sessions): a vault tree of its own, the shared preview transport has no fs answers.
        if model.sessions == nil {
            if let existing = previewQueries[node.id] { return existing }
            let made = NodeQueries(transport: FilesPreviewTransport(vaults: PreviewData.vaults.filter(\.isActive)))
            // "Home lab" knows every command, as in the other sections.
            made.protocolChanged(PreviewSamples.negotiated)
            previewQueries[node.id] = made
            return made
        }
        #endif
        return live
    }

    #if DEBUG
    private static var previewQueries: [NodeID: NodeQueries] = [:]
    #endif
}

private struct FilesScreen: View {
    var node: Node
    var queries: NodeQueries
    @Bindable var workspace: FilesWorkspace

    @Environment(AppModel.self) private var model
    @State private var contents = FolderContents()
    @State private var confirmingDelete: [FileItem] = []
    @State private var openingByID = false
    @State private var recoveryTarget: FileItem?
    @State private var showingTrash = false
    /// Uploads onto taken names, waiting for an answer; the first is on the screen.
    @State private var replacing: [UploadRequest] = []
    /// The account's choice to be asked before an upload replaces a file; nil: the server has no such choice.
    @State private var replaceAsking: ReplaceAsking.Choice?
    /// What the server says of undoing it, for the question before deleting; nil: not known.
    @State private var undoText: String?
    /// Keep on Server, Stop Keeping or Free Server Space, for the chosen items.
    @State private var serverSpace: ServerSpaceRequest?
    /// A download the server has to get from a bucket first, waiting for a yes.
    @State private var askingDownload: PendingDownload?
    @State private var problem: String?
    /// What was just copied by Copy Download Link.
    @State private var copiedLink: String?
    @State private var duplicating = false
    @State private var pendingDuplicates: PendingDuplicates?
    /// The window's width for the browser and the info sidebar together (the sidebar gives way when it's narrow),
    /// kept without redrawing Files on every step of a live resize.
    @State private var measuredWidth = MeasuredWidth()
    /// The sidebar's width at the last redraw: Files redraws when a resize changes it, not on every step.
    @State private var fittedInfoWidth: Double?
    /// The info sidebar's width while its edge is dragged; saved when the drag ends.
    @State private var draggedInfoWidth: Double?

    private struct Duplicate {
        var from: VaultPath
        var to: VaultPath
    }

    private struct PendingDownload {
        var items: [FileItem]
        var needed: ServerSpaceCount
    }

    private final class MeasuredWidth {
        var value: Double = 0
    }

    private struct PendingDuplicates {
        var location: FilesWorkspace.Location
        var paths: Set<String>
        var remainingRefreshes = 12
    }

    var body: some View {
        let vaults = VaultChoices(queries: queries)
        let _ = fittedInfoWidth
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let notice = workspace.linkNotice {
                    LinkNoticeBar(text: notice) { workspace.linkNotice = nil }
                }
                if let vaultID = workspace.vaultID {
                    let choice = vaults.choices.first { $0.id == vaultID }
                    if let choice, !choice.canOpen {
                        ScrollView {
                            Panel {
                                EmptyState(
                                    "Vault Unavailable",
                                    systemImage: "folder.badge.questionmark",
                                    message: choice.isActive
                                        ? "Your account can no longer open files in this vault."
                                        : "This vault is inactive."
                                ) {
                                    Button("Retry") { Task { await vaults.refresh() } }
                                    Button("Back to Vault List") { workspace.showVaultChooser() }
                                }
                            }
                            .padding(Theme.pagePadding)
                        }
                    } else {
                        browser(vaultID: vaultID, check: choice?.identityCheck)
                    }
                } else {
                    chooseVault(vaults)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            infoSidebar(vaults)
        }
        .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { width in
            measuredWidth.value = width
            let fitted = fittedInfo(available: width)
            if fitted != fittedInfoWidth { fittedInfoWidth = fitted }
        }
        .onChange(of: [workspace.preferences.infoShown ? 1 : 0, workspace.preferences.infoWidth,
                       draggedInfoWidth ?? -1]) {
            fittedInfoWidth = fittedInfo(available: measuredWidth.value)
        }
        // View ▸ Show Info (⌥⌘I) while Files shows.
        .focusedSceneValue(\.filesInfoMenu, infoMenu(vaults))
        // A daemon without storage.vault.accessible.list: keep the older list fresh instead.
        .task(id: vaults.observation) { await vaults.observe() }
        .task {
            if model.sessions != nil { await model.finderVaults.refresh() }
        }
        .finderRemovalFlow()
        .toolbar { toolbar(vaults) }
        .searchable(text: $workspace.filter, placement: .toolbar, prompt: "Search This Folder")
        .task(id: vaults.openable.map(\.id)) { pickInitialVault(vaults) }
        // Finder's Open in Vaulthalla: the waiting link, once the vault list is known.
        .task(id: LinkFollow(link: workspace.pendingLink, settled: Self.isSettled(vaults.state))) {
            await followLink(vaults)
        }
        .onChange(of: workspace.vaultID, initial: true) { _, id in
            let vault = id.map(String.init) ?? "chooser"
            AppModel.navigationLog.info("Files selection node=\(node.id.rawValue, privacy: .private(mask: .hash)) vault=\(vault, privacy: .private(mask: .hash))")
        }
        // Node ▸ Vault in the menu bar, with ⌃⌘1…⌃⌘9, while Files shows.
        .focusedSceneValue(\.filesVaultMenu, vaultMenu(vaults))
        .sheet(isPresented: $openingByID) {
            OpenVaultSheet { id in workspace.open(vault: id, name: nil) }
        }
        .sheet(item: $recoveryTarget) { item in
            if let vaultID = workspace.vaultID {
                RecoveryHistorySheet(item: item, vaultID: vaultID, node: node, queries: queries)
            }
        }
        // Only its buttons close it, each request by itself: another drop may be waiting behind it.
        .sheet(item: Binding(get: { replacing.first }, set: { _ in })) { request in
            ReplaceSheet(question: request.question) { choice in
                replacing.removeAll { $0.id == request.id }
                Task { replaceAsking = await ReplaceAsking.current(on: queries) }
                guard let choice else { return }
                send(request.question.plan(choice), vaultID: request.vaultID, into: request.folder, folderName: request.folderName)
            }
        }
        .task { replaceAsking = await ReplaceAsking.current(on: queries) }
        .sheet(isPresented: $showingTrash) {
            if let vaultID = workspace.vaultID {
                TrashSheet(vaultID: vaultID, vaultName: workspace.vaultName ?? "this vault", queries: queries)
            }
        }
        .task(id: confirmingDelete.isEmpty) { await loadUndoText() }
        .sheet(item: $serverSpace) { request in
            ServerSpaceSheet(request: request, queries: queries)
                .environment(queries)
        }
        .confirmationDialog(askingDownload.map { BucketFetch.downloadTitle(files: $0.needed.files) } ?? "",
                            isPresented: Binding(get: { askingDownload != nil }, set: { if !$0 { askingDownload = nil } }),
                            titleVisibility: .visible, presenting: askingDownload) { asked in
            // After the dialog is gone: the save panel is a window of its own.
            Button("Download") { Task { download(asked.items) } }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(BucketFetch.downloadQuestion(asked.needed))
        }
        // Whether this account may change what stays on the server.
        .observing(session)
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !confirmingDelete.isEmpty },
                                                              set: { if !$0 { confirmingDelete = [] } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let items = confirmingDelete
                Task { await delete(items) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text([confirmingDelete.contains(where: \.isDirectory) ? "Folders are deleted with everything inside them." : nil,
                  undoText].compactMap(\.self).joined(separator: " "))
        }
        .alert("Couldn't finish that", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .alert("Download link copied", isPresented: Binding(get: { copiedLink != nil }, set: { if !$0 { copiedLink = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(copiedLink ?? "")
        }
        .onAppear {
            let queries = queries
            workspace.transfers.onFoldersChanged = { _, _ in queries.invalidate(prefix: "fs.dir") }
            // A file the server got from a bucket is there now: its marks and what the sidebar says of it.
            workspace.transfers.onServerHasFile = { _ in queries.refreshServerSpace() }
            workspace.quickLook.onServerHasFile = { _ in queries.refreshServerSpace() }
        }
        .onDisappear { workspace.quickLook.discardCopies() }
        #if DEBUG
        .task { await debugSetup() }
        #endif
    }

    // MARK: The server's disk

    private var session: NodeQuery<Ws.Auth.IsAuthenticated> { queries.query(Ws.Auth.IsAuthenticated.self) }

    /// What the items offer about the server's disk: nothing on an older server, in a vault that keeps everything
    /// there, and to an account that may not change the vault. Until the account is known the server decides.
    private func serverSpaceActions(_ items: [FileItem]) -> [ServerSpaceAction] {
        guard queries.managesServerSpace,
              session.value?.user.map(AccessActor.init)?.canEditVaults ?? true else { return [] }
        return ServerSpaceAction.offered(for: items)
    }

    private func ask(_ action: ServerSpaceAction, _ items: [FileItem]) {
        guard let vaultID = workspace.vaultID else { return }
        let listing = queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: workspace.path.rawValue))
        serverSpace = .init(action: action, items: items, vaultID: vaultID,
                            vaultName: listing.value?.vault ?? workspace.vaultName ?? "")
    }

    // MARK: Info sidebar

    /// The open vault the sidebar can describe: one this account opens and this Mac's sign-in has unlocked.
    private func infoVault(_ vaults: VaultChoices) -> Int64? {
        guard let vaultID = workspace.vaultID else { return nil }
        let choice = vaults.choices.first { $0.id == vaultID }
        if let choice, !choice.canOpen { return nil }
        guard !model.identityChecks.lockState(choice?.identityCheck, on: node.id).isLocked else { return nil }
        return vaultID
    }

    /// The sidebar's width in a window `available` wide, nil when it is closed or the window is too narrow for it.
    private func fittedInfo(available: Double) -> Double? {
        guard workspace.preferences.infoShown else { return nil }
        return FileInfoLayout.width(preferred: draggedInfoWidth ?? workspace.preferences.infoWidth,
                                    available: available)
    }

    /// The sidebar's width now, nil when it is closed, has nothing to describe or the window is too narrow for it.
    private func infoWidth(_ vaults: VaultChoices) -> Double? {
        guard infoVault(vaults) != nil else { return nil }
        return fittedInfo(available: measuredWidth.value)
    }

    @ViewBuilder
    private func infoSidebar(_ vaults: VaultChoices) -> some View {
        if let width = infoWidth(vaults), let vaultID = infoVault(vaults) {
            let preferences = workspace.preferences
            let listing = queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: workspace.path.rawValue))
            let shown = contents.shows(vaultID: vaultID, folder: workspace.path)
            FileInfoResizeHandle(width: width,
                                 onDrag: { draggedInfoWidth = $0 },
                                 onEnd: { width in
                                     preferences.setInfoWidth(width)
                                     draggedInfoWidth = nil
                                 })
            FileInfoSidebar(subject: shown ? FileInfoSubject.of(selection: workspace.selection, in: contents.items)
                                : .folder,
                            folderEntry: listing.value?.entry, folderEntries: listing.value?.files.count ?? 0,
                            folder: workspace.path, vaultID: vaultID,
                            vaultName: listing.value?.vault ?? workspace.vaultName ?? "Vault #\(vaultID)",
                            nodeName: node.displayName, width: width, info: workspace.info,
                            thumbnails: workspace.thumbnails, queries: queries)
        }
    }

    private func infoMenu(_ vaults: VaultChoices) -> FilesInfoMenu {
        let preferences = workspace.preferences
        return FilesInfoMenu(shown: preferences.infoShown, available: infoVault(vaults) != nil,
                             toggle: { preferences.toggleInfo() })
    }

    private func infoHelp(_ vaults: VaultChoices) -> String {
        guard workspace.preferences.infoShown else { return "Show the info sidebar (⌥⌘I)" }
        return infoVault(vaults) != nil && infoWidth(vaults) == nil
            ? "The window is too narrow for the info sidebar. Widen it, or click to close the sidebar (⌥⌘I)."
            : "Hide the info sidebar (⌥⌘I)"
    }

    // MARK: Vaults

    @ViewBuilder
    private func chooseVault(_ vaults: VaultChoices) -> some View {
        ScrollView {
            Group {
                switch vaults.state {
                case .idle, .loading:
                    LoadingPanel(subject: "vaults")
                case .failed(let error):
                    ProblemPanel(problem: QueryProblem(error), node: node, subject: "vaults") {
                        Task { await vaults.refresh() }
                    }
                case .loaded(let choices, _):
                    if initialVault(vaults) != nil {
                        LoadingPanel(subject: "files")
                    } else if choices.contains(where: \.canOpen) {
                        vaultChooser(vaults)
                    } else {
                        Panel {
                            EmptyState(
                                vaults.usesLegacy ? "No vaults listed for this account" : "No vaults to open",
                                systemImage: "folder.badge.questionmark",
                                message: Self.noVaultsMessage(choices, legacy: vaults.usesLegacy)
                            ) {
                                Button("Open Vault by ID…") { openingByID = true }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
            }
            .padding(Theme.pagePadding)
        }
    }

    private static func noVaultsMessage(_ choices: [VaultChoice], legacy: Bool) -> String {
        if legacy {
            return "This node lists only the vaults this account may manage. Vaults shared with it through a role can still be opened by their ID."
        }
        let manageOnly = choices.filter { $0.access == .manageOnly }.count
        if choices.isEmpty {
            return "No vault is shared with this account. Ask an administrator for a vault role."
        }
        if choices.allSatisfy({ $0.access == .browse }) {
            return "Every vault this account can open is inactive."
        }
        if manageOnly == choices.count {
            return manageOnly == 1
                ? "This account can manage a vault but can't open its files. A vault role gives file access."
                : "This account can manage \(manageOnly) vaults but can't open their files. A vault role gives file access."
        }
        return choices.count == 1
            ? "This account reaches a vault, but its roles don't let it open the files. A vault role gives file access."
            : "This account reaches \(choices.count) vaults, but its roles don't let it open their files. A vault role gives file access."
    }

    /// Several vaults and none chosen yet: each one to pick, with its shortcut, and where to switch later.
    private func vaultChooser(_ vaults: VaultChoices) -> some View {
        let openable = vaults.openable
        let unopenable = vaults.unopenable.count
        return Panel(title: "Choose a Vault",
                     subtitle: "This node has \(openable.count) vaults you can open"
                        + (unopenable > 0 ? " (\(unopenable) more you can't)" : "")
                        + ". Switch any time with the Vault menu at the left of the toolbar.") {
            VStack(spacing: 0) {
                ForEach(Array(openable.enumerated()), id: \.element.id) { position, vault in
                    if position > 0 { Divider().opacity(0.5) }
                    HStack(spacing: 8) {
                        VaultChooserRow(vault: vault, shortcut: FilesVaultMenu.shortcutText(position),
                                        lock: model.identityChecks.lockState(vault.identityCheck, on: node.id)) {
                            workspace.open(vault: vault.id, name: vault.name)
                        }
                        VaultFinderControl(node: node, vaultID: vault.id, name: vault.name,
                                           canAdd: queries.isConnected && vault.canOpen)
                    }
                }
            }
        } actions: {
            Button("Open Vault by ID…") { openingByID = true }
                .controlSize(.small)
        }
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
    }

    /// The vault Files opens by itself: the one last used here, else the only one there is. Several and no memory:
    /// none, and the chooser asks.
    private func initialVault(_ vaults: VaultChoices) -> VaultChoice? {
        let openable = vaults.openable
        if let id = workspace.browserStart.suggestedVault(remembered: workspace.rememberedVaultID,
                                                          openable: openable.map(\.id)) {
            return openable.first { $0.id == id }
        }
        #if DEBUG
        // PREVIEW DATA: the first vault, as screenshots expect (`-VHDebugFilesChooser YES` shows the chooser).
        if workspace.browserStart == .automatic, model.sessions == nil,
           !UserDefaults.standard.bool(forKey: "VHDebugFilesChooser") { return openable.first }
        #endif
        return nil
    }

    private func pickInitialVault(_ vaults: VaultChoices) {
        guard !Task.isCancelled, workspace.vaultID == nil, workspace.pendingLink == nil,
              let vault = initialVault(vaults) else { return }
        workspace.open(vault: vault.id, name: vault.name)
    }

    // MARK: Links

    private struct LinkFollow: Hashable {
        var link: FilesLink?
        var settled: Bool
    }

    /// Whether the vault list answered (or failed): a link waits until then.
    private static func isSettled(_ state: QueryState<[VaultChoice]>) -> Bool {
        switch state {
        case .idle, .loading: false
        case .loaded, .failed: true
        }
    }

    /// Follows the waiting `vaulthalla://files` link (``FilesLinkResolver``): the vault, then the nearest folder that
    /// exists, asking the node with the listing Files shows anyway (`fs.dir.list`).
    private func followLink(_ vaults: VaultChoices) async {
        guard let link = workspace.pendingLink, Self.isSettled(vaults.state) else { return }
        var known: [Int64: Bool]?
        if case .loaded(let choices, _) = vaults.state {
            known = Dictionary(choices.map { ($0.id, $0.canOpen) }, uniquingKeysWith: { $0 || $1 })
        }
        let queries = queries
        let vaultID = link.vault.vaultID
        let landing = await FilesLinkResolver.land(link, vaults: known) { folder in
            await Self.probe(queries, vaultID: vaultID, folder: folder)
        }
        guard !Task.isCancelled else { return }
        workspace.finish(link, at: landing, vaultName: vaults.choices.first { $0.id == vaultID }?.name)
    }

    private static func probe(_ queries: NodeQueries, vaultID: Int64, folder: VaultPath) async -> FolderProbe {
        let listing = queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: folder.rawValue))
        await listing.refresh()
        switch listing.error {
        case nil:
            guard let value = listing.value else { return .failed }
            return .listed(Set(value.files.map(\.name)))
        case .notFound, .invalid:
            return .missing
        default:
            return .failed
        }
    }

    /// What the menu bar's Node ▸ Vault offers: the vaults the browser can open, in the chooser's order.
    private func vaultMenu(_ vaults: VaultChoices) -> FilesVaultMenu {
        let workspace = workspace
        return FilesVaultMenu(
            entries: vaults.openable.map { .init(id: $0.id, name: $0.name) },
            current: workspace.vaultID,
            open: { id in
                guard let vault = vaults.openable.first(where: { $0.id == id }) else { return }
                workspace.open(vault: vault.id, name: vault.name)
            },
            openByID: { openingByID = true })
    }

    // MARK: Browser

    /// The open vault. A protected vault this Mac's sign-in hasn't passed shows its identity check in place (nothing
    /// is listed until it passed); an unlocked one shows its time left and Lock Now.
    @ViewBuilder
    private func browser(vaultID: Int64, check: WsModel.VaultIdentityCheck?) -> some View {
        let lock = model.identityChecks.lockState(check, on: node.id)
        if lock.isLocked {
            PathBar(path: workspace.path,
                    onSelect: { workspace.navigate(to: $0) }, onDrop: { _, _ in })
            Divider().opacity(0.5)
            VaultLockedPrompt(node: node, vaultID: vaultID, vaultName: workspace.vaultName ?? "This vault")
        } else {
            unlockedBrowser(vaultID: vaultID, lock: lock)
        }
    }

    @ViewBuilder
    private func unlockedBrowser(vaultID: Int64, lock: VaultLockState) -> some View {
        let listing = queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: workspace.path.rawValue))
        let problem = blockingProblem(listing)
        let name = listing.value?.vault ?? workspace.vaultName ?? "Vault #\(vaultID)"
        HStack(spacing: 4) {
            PathBar(path: workspace.path, onSelect: { workspace.navigate(to: $0) },
                    onDrop: { urls, folder in upload(urls, into: folder) })
            VaultFinderControl(node: node, vaultID: vaultID, name: name,
                               canAdd: queries.isConnected && problem == nil && listing.value != nil)
                .padding(.trailing, 12)
        }
        Divider().opacity(0.5)
        VaultUnlockedBar(node: node, state: lock)
        if problem == nil, listing.value?.entry.store == WsModel.FsEntryBase.Store.cloud { CloudFolderLine() }
        if problem == nil, let error = listing.refreshError ?? (queries.isConnected ? nil : WsError.disconnected),
           let at = listing.updatedAt {
            StaleBanner(node: node, updatedAt: at, refreshError: error, connected: queries.isConnected)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        Group {
            if let problem {
                failedFolder(problem, listing: listing)
            } else if workspace.viewMode == .columns, !Self.isIdentityOutcome(listing) {
                // Columns stay on screen while a folder loads: each column says its own state.
                FileColumnsBrowser(queries: queries, workspace: workspace, vaultID: vaultID, current: contents,
                                   listing: listing, actions: actions(vaultID: vaultID))
                    .id(vaultID)
            } else {
                switch listing.state {
                case .idle, .loading:
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let error) where IdentityCheck.isIdentityOutcome(error):
                    // The check was dismissed, paused or couldn't run: the vault stays locked, said quietly in place.
                    VaultLockedPrompt(node: node, vaultID: vaultID, vaultName: workspace.vaultName ?? "This vault",
                                      reason: error.message) {
                        Task { await listing.refresh() }
                    }
                case .failed(let error):
                    failedFolder(QueryProblem(error), listing: listing)
                case .loaded where !contents.shows(vaultID: vaultID, folder: workspace.path):
                    ProgressView().controlSize(.small)
                case .loaded:
                    folderView(vaultID: vaultID)
                        .id(FilesWorkspace.Location(vaultID: vaultID, path: workspace.path))
                        .overlay(alignment: .center) { emptyFolderNote }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        folderStatus(listing, problem: problem)
            .task(id: duplicatePollPaths(listing)) {
                guard duplicatePollPaths(listing) != nil else { return }
                await listing.observe(polling: .seconds(1))
            }
            .onChange(of: listing.updatedAt) { _, _ in selectDuplicatesIfListed(listing) }
            .onChange(of: workspace.path) { _, _ in pendingDuplicates = nil }
            .onChange(of: workspace.vaultID) { _, _ in pendingDuplicates = nil }
            .onChange(of: workspace.selection) { _, _ in pendingDuplicates = nil }
    }

    private static func isIdentityOutcome(_ listing: NodeQuery<Ws.Fs.Dir.List>) -> Bool {
        if case .failed(let error) = listing.state { return IdentityCheck.isIdentityOutcome(error) }
        return false
    }

    private func folderStatus(_ listing: NodeQuery<Ws.Fs.Dir.List>, problem: QueryProblem?) -> some View {
        let vaultID = listing.payload.vaultID
        return StatusBar(shown: contents.items.count, total: contents.total, selected: workspace.selection.count,
                         filtered: !workspace.filter.isEmpty)
        .observing(listing)
        .onChange(of: ObjectIdentifier(listing)) { refreshContents(listing) }
        .onChange(of: listing.updatedAt) { refreshContents(listing) }
        .onChange(of: problem) { refreshContents(listing) }
        .onChange(of: listingPhase(listing), initial: true) { _, phase in
            AppModel.navigationLog.info("Files listing node=\(node.id.rawValue, privacy: .private(mask: .hash)) vault=\(vaultID, privacy: .private(mask: .hash)) state=\(phase, privacy: .public)")
        }
        .onChange(of: workspace.sort) { refreshContents(listing) }
        .onChange(of: workspace.filter) { refreshContents(listing) }
        .onChange(of: workspace.showHidden) { refreshContents(listing) }
        .onChange(of: listing.value?.vault) { _, name in if let name { workspace.vaultName = name } }
        .onAppear { refreshContents(listing) }
    }

    private func duplicatePollPaths(_ listing: NodeQuery<Ws.Fs.Dir.List>) -> Set<String>? {
        guard let pendingDuplicates, pendingDuplicates.remainingRefreshes > 0, queries.isConnected,
              listing.error == nil, pendingDuplicates.location.vaultID == listing.payload.vaultID,
              pendingDuplicates.location.path.rawValue == listing.payload.path else { return nil }
        return pendingDuplicates.paths
    }

    private func blockingProblem(_ listing: NodeQuery<Ws.Fs.Dir.List>) -> QueryProblem? {
        guard let error = listing.refreshError else { return nil }
        let problem = QueryProblem(error)
        switch problem {
        case .denied, .notFound: return problem
        default: return nil
        }
    }

    private func listingPhase(_ listing: NodeQuery<Ws.Fs.Dir.List>) -> String {
        if listing.error != nil { return "failed" }
        switch listing.state {
        case .idle, .loading: return "loading"
        case .loaded: return "loaded"
        case .failed: return "failed"
        }
    }

    private func failedFolder(_ problem: QueryProblem, listing: NodeQuery<Ws.Fs.Dir.List>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.stackSpacing) {
                ProblemPanel(problem: problem, node: node, subject: "this folder") {
                    Task { await listing.refresh() }
                }
                HStack {
                    if problem == .offline {
                        Button("Retry Connection") { model.testConnection(for: node.id) }
                            .disabled(!model.canTestConnection(for: node.id))
                    }
                    Button("Back to Vault List") { workspace.showVaultChooser() }
                }
            }
            .padding(Theme.pagePadding)
        }
    }

    private func refreshContents(_ listing: NodeQuery<Ws.Fs.Dir.List>) {
        contents.update(listing: blockingProblem(listing) == nil ? listing.value : nil,
                        listedAt: listing.updatedAt, vaultID: listing.payload.vaultID, folder: workspace.path,
                        sort: workspace.sort, filter: workspace.filter, showHidden: workspace.showHidden)
    }

    @ViewBuilder
    private var emptyFolderNote: some View {
        if contents.items.isEmpty, !contents.isComputing, contents.generation > 0 {
            VStack(spacing: 6) {
                Image(systemName: workspace.filter.isEmpty ? "folder" : "magnifyingglass")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.fgFaint)
                Text(workspace.filter.isEmpty ? "This folder is empty" : "No matches in this folder")
                    .font(.callout)
                    .foregroundStyle(.fgSubtle)
                if workspace.filter.isEmpty {
                    Text("Drop files here, or use Upload, to add them.")
                        .font(.caption)
                        .foregroundStyle(.fgFaint)
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// Icons, list or gallery for the open folder (columns list several folders: ``FileColumnsBrowser``).
    @ViewBuilder
    private func folderView(vaultID: Int64) -> some View {
        switch workspace.viewMode {
        case .icons, .columns:
            let preferences = workspace.preferences
            FileGridView(items: contents.items, generation: contents.generation, selection: $workspace.selection,
                         renameRequest: $workspace.renameRequest,
                         folder: workspace.path, vaultID: vaultID, actions: actions(vaultID: vaultID),
                         quickLook: workspace.quickLook, thumbnails: workspace.thumbnails,
                         iconSize: preferences.iconSize, setIconSize: { preferences.setIconSize($0) })
        case .list:
            FileListView(items: contents.items, generation: contents.generation, selection: $workspace.selection,
                         sort: $workspace.sort, renameRequest: $workspace.renameRequest, folder: workspace.path,
                         vaultID: vaultID, actions: actions(vaultID: vaultID), quickLook: workspace.quickLook,
                         thumbnails: workspace.thumbnails)
        case .gallery:
            FileGalleryView(items: contents.items, generation: contents.generation, selection: $workspace.selection,
                            renameRequest: $workspace.renameRequest, folder: workspace.path, vaultID: vaultID,
                            actions: actions(vaultID: vaultID), quickLook: workspace.quickLook,
                            thumbnails: workspace.thumbnails, renders: workspace.renders,
                            preferences: workspace.preferences)
        }
    }

    private var selectedItems: [FileItem] {
        guard let id = workspace.vaultID, contents.shows(vaultID: id, folder: workspace.path) else { return [] }
        return contents.items.filter { workspace.selection.contains($0.id) }
    }

    // MARK: Actions

    private func actions(vaultID: Int64) -> BrowserActions {
        let transfers = workspace.transfers
        return BrowserActions(
            open: { open($0) },
            reveal: { folder, child in workspace.navigate(to: folder, selecting: child) },
            canGo: { forward in forward ? workspace.canGoForward : workspace.canGoBack },
            go: { forward in forward ? workspace.goForward() : workspace.goBack() },
            quickLook: { workspace.quickLook.toggle(selectedItems, vaultID: vaultID) },
            requestRename: { item in workspace.renameRequest = item.path },
            commitRename: { item, name in Task { await rename(item, to: name, vaultID: vaultID) } },
            delete: { confirmingDelete = selectedItems },
            parent: { workspace.goToParent() },
            copy: { copySelection() },
            duplicate: { items in Task { await duplicate(items, vaultID: vaultID) } },
            paste: { move in Task { await paste(move: move) } },
            dropFiles: { urls, folder in upload(urls, into: folder) },
            dropEntries: { paths, folder, copy in Task { await transfer(paths, into: folder, copy: copy) } },
            promiseDownload: { item, url in await transfers.download(item, vaultID: vaultID, to: url) },
            menu: { items in menu(for: items, vaultID: vaultID) },
            visible: { _ in })
    }

    private func open(_ item: FileItem) {
        if item.isDirectory {
            workspace.navigate(to: item.path)
        } else if let vaultID = workspace.vaultID {
            workspace.selection = [item.id]
            if !workspace.quickLook.isVisible { workspace.quickLook.toggle([item], vaultID: vaultID) }
        }
    }

    private func copySelection() {
        guard let vaultID = workspace.vaultID, !selectedItems.isEmpty else { return }
        workspace.clipboard = .init(vaultID: vaultID, paths: selectedItems.map(\.path))
    }

    private func duplicatePlan(_ items: [FileItem], vaultID: Int64) -> [Duplicate] {
        let folder = workspace.path
        let listing = queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: folder.rawValue))
        var taken = Set(listing.value?.files.map(\.name) ?? contents.items.map(\.name))
        return items.map { item in
            let name = VaultPath.duplicateName(item.name, taken: taken, isDirectory: item.isDirectory)
            taken.insert(name)
            return Duplicate(from: item.path, to: folder.appending(name))
        }
    }

    private func duplicateRefusal(_ plan: [Duplicate], vaultID: Int64) async -> String? {
        for item in plan {
            if let reason = await queries.duplicateRefusal(vaultID: vaultID, from: item.from, to: item.to) {
                return reason
            }
        }
        return nil
    }

    private func duplicate(_ items: [FileItem], vaultID: Int64) async {
        let folder = workspace.path
        guard !duplicating, !items.isEmpty, workspace.vaultID == vaultID,
              items.allSatisfy({ $0.path.parent == folder }) else { return }
        duplicating = true
        defer { duplicating = false }
        let originalSelection = workspace.selection
        let plan = duplicatePlan(items, vaultID: vaultID)
        if let reason = await duplicateRefusal(plan, vaultID: vaultID) {
            problem = reason
            return
        }
        guard workspace.vaultID == vaultID, workspace.path == folder else { return }
        var copied: Set<String> = []
        var failures: [String] = []
        for item in plan {
            let error = await runMutation(Ws.Fs.Entry.Copy.self,
                                          .init(vaultID: vaultID, from: item.from.rawValue, to: item.to.rawValue)) {
                _ = copied.insert(VaultPath(normalizing: $0.to).rawValue)
            }
            if let error { failures.append("“\(item.from.name)”: \(error.message)") }
        }
        if !copied.isEmpty, workspace.vaultID == vaultID, workspace.path == folder,
           workspace.selection == originalSelection {
            pendingDuplicates = .init(location: .init(vaultID: vaultID, path: folder), paths: copied)
            let listing = queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: folder.rawValue))
            selectDuplicatesIfListed(listing)
        }
        if !failures.isEmpty {
            problem = "Some items couldn't be duplicated.\n" + failures.prefix(5).joined(separator: "\n")
        }
    }

    private func selectDuplicatesIfListed(_ listing: NodeQuery<Ws.Fs.Dir.List>) {
        guard var pending = pendingDuplicates,
              pending.location == .init(vaultID: listing.payload.vaultID, path: workspace.path),
              pending.location.path.rawValue == listing.payload.path,
              let files = listing.value?.files else { return }
        let listedPaths = Set(files.map { entry in
            entry.path.isEmpty ? pending.location.path.appending(entry.name).rawValue
                : VaultPath(normalizing: entry.path).rawValue
        })
        if pending.paths.isSubset(of: listedPaths) {
            workspace.filter = ""
            workspace.selection = pending.paths
            pendingDuplicates = nil
        } else if pending.remainingRefreshes > 0 {
            pending.remainingRefreshes -= 1
            pendingDuplicates = pending
        }
    }

    private func paste(move: Bool) async {
        guard let clipboard = workspace.clipboard, clipboard.vaultID == workspace.vaultID else { return }
        await transfer(clipboard.paths, into: workspace.path, copy: !move, duplicating: true)
        if move { workspace.clipboard = nil }
    }

    /// Moves or copies entries with the node's `fs.entry.move` / `fs.entry.copy`. A copy into the folder it came
    /// from gets Finder's "name copy".
    private func transfer(_ paths: [VaultPath], into folder: VaultPath, copy: Bool, duplicating: Bool = false) async {
        guard let vaultID = workspace.vaultID else { return }
        var taken = Set(contents.items.map(\.name))
        var failures: [String] = []
        for path in paths {
            if !copy, path.parent == folder { continue }
            if !copy, path.contains(folder) {
                failures.append("“\(path.name)” can't be moved into itself.")
                continue
            }
            var name = path.name
            if copy, duplicating, path.parent == folder {
                let isDirectory = contents.items.first { $0.path == path }?.isDirectory ?? false
                name = VaultPath.duplicateName(name, taken: taken, isDirectory: isDirectory)
                taken.insert(name)
            }
            let target = folder.appending(name)
            let result: WsError?
            if copy {
                result = await runMutation(Ws.Fs.Entry.Copy.self,
                                           .init(vaultID: vaultID, from: path.rawValue, to: target.rawValue))
            } else {
                result = await runMutation(Ws.Fs.Entry.Move.self,
                                           .init(vaultID: vaultID, from: path.rawValue, to: target.rawValue))
            }
            if let result { failures.append("“\(path.name)”: \(result.message)") }
        }
        if !failures.isEmpty {
            problem = "\(copy ? "Copying" : "Moving") didn't finish.\n" + failures.prefix(5).joined(separator: "\n")
        }
    }

    private func rename(_ item: FileItem, to name: String, vaultID: Int64) async {
        guard name != item.name else { return }
        if let reason = VaultPath.problem(withName: name) {
            problem = reason
            return
        }
        let target = item.path.parent.appending(name)
        if let error = await runMutation(Ws.Fs.Entry.Rename.self,
                                         .init(vaultID: vaultID, from: item.path.rawValue, to: target.rawValue)) {
            problem = "“\(item.name)” wasn't renamed: \(error.message)"
        } else if workspace.vaultID == vaultID, workspace.path == item.path.parent {
            workspace.selection = [target.rawValue]
        }
    }

    /// The server that has no `trash.*` empties its trash with every sync: nothing is promised then.
    private var hasTrash: Bool { queries.supports(command: .trashList) != .no }

    private func loadUndoText() async {
        undoText = nil
        let paths = confirmingDelete.map(\.path.rawValue)
        guard !paths.isEmpty, let vaultID = workspace.vaultID, hasTrash else { return }
        let query = queries.query(Ws.Trash.Check.self, .init(vaultID: vaultID, paths: paths))
        await query.refresh()
        if confirmingDelete.map(\.path.rawValue) == paths { undoText = query.value?.check.text }
    }

    private func delete(_ items: [FileItem]) async {
        guard let vaultID = workspace.vaultID else { return }
        var failures: [String] = []
        for item in items {
            if let error = await runMutation(Ws.Fs.Entry.Delete.self, .init(vaultID: vaultID, path: item.path.rawValue)) {
                failures.append("“\(item.name)”: \(error.message)")
            }
        }
        workspace.selection.subtract(items.map(\.id))
        if !failures.isEmpty { problem = "Some items weren't deleted.\n" + failures.prefix(5).joined(separator: "\n") }
    }

    /// ⇧⌘N: a new folder named like Finder's, renamed in place once it shows.
    private func newFolder() async {
        guard let vaultID = workspace.vaultID else { return }
        let name = VaultPath.uniqueName("untitled folder", taken: Set(contents.items.map(\.name)))
        let path = workspace.path.appending(name)
        if let error = await runMutation(Ws.Fs.Dir.Create.self, .init(vaultID: vaultID, path: path.rawValue)) {
            problem = "The folder wasn't created: \(error.message)"
        } else if workspace.vaultID == vaultID, workspace.path == path.parent {
            workspace.filter = ""
            workspace.selection = [path.rawValue]
            workspace.renameRequest = path
        }
    }

    /// Runs a mutation with the data layer (invalidating listings), asking the daemon's confirmation when it wants
    /// one. Returns the failure, nil on success.
    private func runMutation<R: WsRequest>(_ request: R.Type, _ payload: R.Payload,
                                           onSuccess: (R.Response) -> Void = { _ in }) async -> WsError?
    where R.Payload: Decodable {
        var result = await queries.perform(R.self, payload, invalidating: ["fs.dir", "fs.list", "recovery.list"])
        while true {
            switch result {
            case .success(let response):
                onSuccess(response)
                return nil
            case .failure(let error): return error
            case .needsConfirmation(let request):
                guard request.isAcceptable, await ServerConfirmationPrompt.ask(request.message) else {
                    return .cancelled
                }
                result = await queries.accept(request)
            }
        }
    }

    // MARK: Transfers

    private func upload(_ urls: [URL], into folder: VaultPath) {
        guard let vaultID = workspace.vaultID else { return }
        let folderName = folder.isRoot ? (workspace.vaultName ?? "the vault") : folder.name
        Task {
            let files = await LocalFiles.uploadItems(from: urls)
            guard !files.isEmpty else {
                problem = "Nothing to upload: the dropped items contain no files."
                return
            }
            await ask(files, vaultID: vaultID, into: folder, folderName: folderName)
        }
    }

    /// Uploads at once when every name is free; otherwise the person is asked first, once for all of them.
    private func ask(_ files: [VaultLanes.UploadFile], vaultID: Int64, into folder: VaultPath, folderName: String) async {
        if let question = await ReplaceQuestion.ask(files, vaultID: vaultID, into: folder.rawValue, on: queries) {
            if question.isAsked {
                replacing.append(.init(question: question, vaultID: vaultID, folder: folder, folderName: folderName))
            } else {
                send(question.plan(.replace), vaultID: vaultID, into: folder, folderName: folderName, note: question.doneNote)
            }
        } else {
            send(files, vaultID: vaultID, into: folder, folderName: folderName)
        }
    }

    private func send(_ files: [VaultLanes.UploadFile], vaultID: Int64, into folder: VaultPath, folderName: String,
                      note: String? = nil) {
        workspace.transfers.upload(files, vaultID: vaultID, into: folder, folderName: folderName, note: note)
    }

    /// `vaultID`: ask again there only, of the vaults where the account isn't asked even when the old content is lost.
    private func setAsksBeforeReplacing(_ ask: Bool, in vaultID: Int64? = nil) {
        let before = replaceAsking
        if vaultID == nil { replaceAsking?.ask = ask }
        Task {
            if let failure = await ReplaceAsking.set(ask, in: vaultID, on: queries) {
                replaceAsking = before
                problem = failure
            } else if let now = await ReplaceAsking.current(on: queries) {
                replaceAsking = now
            }
        }
    }

    private func chooseUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        panel.message = "Choose files or folders to upload to \(workspace.path.isRoot ? (workspace.vaultName ?? "the vault") : workspace.path.name)."
        guard panel.runModal() == .OK else { return }
        upload(panel.urls, into: workspace.path)
    }

    /// Asks first when the server has to get a lot from a bucket before it can send it, then downloads.
    private func startDownload(_ items: [FileItem]) {
        guard let vaultID = workspace.vaultID, !items.isEmpty else { return }
        Task {
            let needed = await BucketFetch.needed(for: items, vaultID: vaultID, on: queries)
            guard workspace.vaultID == vaultID else { return }
            if BucketFetch.asks(needed.bytes) {
                askingDownload = .init(items: items, needed: needed)
            } else {
                download(items)
            }
        }
    }

    /// Downloads the selection: one item to a place chosen in a save panel, several into a chosen folder. Folders
    /// come as the node's ZIP.
    private func download(_ items: [FileItem]) {
        guard let vaultID = workspace.vaultID, !items.isEmpty else { return }
        let transfers = workspace.transfers
        if items.count == 1, let item = items.first {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = TransferCenter.downloadName(for: item)
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            panel.prompt = "Download"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            transfers.isPanelShown = true
            Task { await transfers.download(item, vaultID: vaultID, to: url) }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            panel.prompt = "Download Here"
            panel.message = "Choose where to save \(items.count) items."
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            transfers.isPanelShown = true
            for item in items { transfers.download(item, vaultID: vaultID, into: folder) }
        }
    }

    // MARK: Menus

    private func menu(for items: [FileItem], vaultID: Int64) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String? = nil, enabled: Bool = true, _ action: @escaping () -> Void) {
            let entry = ClosureMenuItem.make(title: title, action: action)
            if let symbol { entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            entry.isEnabled = enabled
            menu.addItem(entry)
        }
        if items.isEmpty {
            add("New Folder", "folder.badge.plus") { Task { await newFolder() } }
            add("Upload…", "square.and.arrow.up") { chooseUpload() }
            if hasTrash { add("Show Trash…", "trash") { showingTrash = true } }
            if let clipboard = workspace.clipboard, clipboard.vaultID == vaultID {
                menu.addItem(.separator())
                let count = clipboard.paths.count
                add(count == 1 ? "Paste Item" : "Paste \(count) Items") { Task { await paste(move: false) } }
                add(count == 1 ? "Move Item Here" : "Move \(count) Items Here") { Task { await paste(move: true) } }
            }
            return menu
        }
        let single = items.count == 1 ? items.first : nil
        if let single {
            add(single.isDirectory ? "Open" : "Quick Look", single.isDirectory ? "folder" : "eye") { open(single) }
        } else {
            add("Quick Look \(items.count) Items", "eye") { workspace.quickLook.toggle(items, vaultID: vaultID) }
        }
        add(items.count == 1 ? "Download…" : "Download \(items.count) Items…", "arrow.down.circle") { startDownload(items) }
        menu.addItem(.separator())
        if let single {
            add("Rename", "pencil") { workspace.renameRequest = single.path }
        }
        add(items.count == 1 ? "Copy" : "Copy \(items.count) Items", "doc.on.doc") {
            workspace.clipboard = .init(vaultID: vaultID, paths: items.map(\.path))
        }
        addDuplicate(to: menu, items: items, vaultID: vaultID)
        if let single { addDownloadLink(to: menu, item: single, vaultID: vaultID) }
        let space = serverSpaceActions(items)
        if !space.isEmpty {
            menu.addItem(.separator())
            let current = ServerSpaceAction.current(of: items)
            for action in space {
                add("\(action.title)…", action.symbol) { ask(action, items) }
                menu.items.last?.state = action == current ? .on : .off
            }
        }
        if let single {
            menu.addItem(.separator())
            add("Recovery History…", "clock.arrow.circlepath") { recoveryTarget = single }
        }
        menu.addItem(.separator())
        add(items.count == 1 ? "Delete…" : "Delete \(items.count) Items…", "trash") { confirmingDelete = items }
        return menu
    }

    private func addDownloadLink(to menu: NSMenu, item: FileItem, vaultID: Int64) {
        let policy = SharingPolicy(queries.query(Ws.Settings.Policy.Get.self).value?.policy.sharing)
        guard !item.isSymlink, policy.modes.contains(.public) else { return }
        let entry = NSMenuItem(title: "Copy Download Link", action: nil, keyEquivalent: "")
        entry.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        let choices = NSMenu()
        for lifetime in DownloadLinkLifetime.allCases {
            choices.addItem(ClosureMenuItem.make(title: lifetime.title) {
                Task { await copyDownloadLink(item, lifetime: lifetime, vaultID: vaultID) }
            })
        }
        entry.submenu = choices
        menu.addItem(.separator())
        menu.addItem(entry)
    }

    /// A public download-only link whose address is the file itself, on the pasteboard once it's known to work.
    private func copyDownloadLink(_ item: FileItem, lifetime: DownloadLinkLifetime, vaultID: Int64) async {
        // The address first: cancelling here leaves no link behind.
        var found = DirectDownloadLink.savedOrigin(node: node.id.rawValue)
        if found == nil { found = await queries.shareLinkOrigin() }
        if IssuedLink.url(path: "/", origin: found) == nil {
            guard let typed = await WebAddressPrompt.ask(nodeName: node.displayName) else { return }
            guard let origin = DirectDownloadLink.origin(typed: typed) else {
                problem = "“\(typed)” isn't a web address."
                return
            }
            DirectDownloadLink.saveOrigin(origin, node: node.id.rawValue)
            found = origin
        }

        let preset = SharePreset.download
        let expiry = lifetime.expiry()
        typealias Payload = Ws.Share.Link.Create.Payload
        let expires: Nullable<Payload.ExpiresAt> = if let expiry { .value(.string(expiry.formatted(.iso8601))) } else { .null }
        let payload = Payload(
            vaultID: vaultID, rootEntryID: item.entry.id, rootPath: item.path.rawValue,
            targetType: item.isDirectory ? .directory : .file, linkType: preset.linkType, accessMode: .public,
            allowedOps: .array(preset.operations(isDirectory: item.isDirectory).map(\.payloadItem)),
            name: .value(item.name), publicLabel: .value(item.name),
            expiresAt: expires,
            duplicatePolicy: .value(.reject),
            publicRoleAssignment: .value(.init(vaultRoleName: .value(preset.roleName))),
            recipientRoleAssignments: .value([]))
        var made: Ws.Share.Link.Create.Response?
        let error = await runMutation(Ws.Share.Link.Create.self, payload) { made = $0 }
        if let error {
            if error != .cancelled { problem = "The download link wasn't created: \(error.message)" }
            return
        }
        guard let made else { return }
        queries.invalidate(prefix: "share.link")
        guard let url = IssuedLink.url(path: DirectDownloadLink.path(token: made.publicToken), origin: found) else { return }

        let checked = await DirectDownloadLink.check(url)
        if case .refused(let status) = checked {
            // Never hand out a link that doesn't download: take it back, and ask for the address again next time.
            let left = await runMutation(Ws.Share.Link.Revoke.self, .init(id: made.share.id))
            DirectDownloadLink.saveOrigin(nil, node: node.id.rawValue)
            problem = "\(url.host() ?? "The node") didn't answer with the file (HTTP \(status)), so "
                + (left == nil ? "the link was revoked." : "revoke the link in Shares.")
                + " Check that the node's Vaulthalla is up to date and that its web address is right, then try again."
            return
        }

        ShareClipboard.copy(url.absoluteString)
        let until = expiry.map { "until \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "until you revoke it"
        var lines = ["Anyone with the link can download “\(item.name)”\(item.isDirectory ? " as a ZIP" : "") \(until). Revoke it any time in Shares."]
        if case .unreachable(let reason) = checked { lines.append("This Mac couldn't check that it works: \(reason)") }
        lines += made.warnings ?? []
        copiedLink = lines.joined(separator: "\n\n")
    }

    private func addDuplicate(to menu: NSMenu, items: [FileItem], vaultID: Int64) {
        let entry = ClosureMenuItem.make(title: "Duplicate") { Task { await duplicate(items, vaultID: vaultID) } }
        entry.image = NSImage(systemSymbolName: "plus.square.on.square", accessibilityDescription: nil)
        entry.keyEquivalent = "d"
        entry.isEnabled = false
        menu.addItem(entry)
        let reason = NSMenuItem(title: duplicating ? "Duplicating items…" : "Checking copy permission…",
                                action: nil, keyEquivalent: "")
        reason.isEnabled = false
        menu.addItem(reason)
        guard !duplicating else { return }
        let plan = duplicatePlan(items, vaultID: vaultID)
        Task { [weak entry, weak reason] in
            if let refusal = await duplicateRefusal(plan, vaultID: vaultID) {
                reason?.title = refusal
            } else {
                entry?.isEnabled = true
                reason?.isHidden = true
            }
        }
    }

    private var deleteTitle: String {
        confirmingDelete.count == 1 ? "Delete “\(confirmingDelete[0].name)”?" : "Delete \(confirmingDelete.count) items?"
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private func toolbar(_ vaults: VaultChoices) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            ControlGroup {
                Button("Back", systemImage: "chevron.left") { workspace.goBack() }
                    .disabled(!workspace.canGoBack)
                    .keyboardShortcut("[", modifiers: .command)
                Button("Forward", systemImage: "chevron.right") { workspace.goForward() }
                    .disabled(!workspace.canGoForward)
                    .keyboardShortcut("]", modifiers: .command)
            }
            .help("Go back or forward")
        }
        // The vault, Finder's location spot: a titled pop-up like the other sections' Vault pickers.
        ToolbarItem(placement: .navigation) {
            vaultPicker(vaults)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("View", selection: $workspace.viewMode) {
                ForEach(FileViewMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.systemImage).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .help("Show items as icons, in a list, in columns or in a gallery")

            Button("New Folder", systemImage: "folder.badge.plus") { Task { await newFolder() } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(workspace.vaultID == nil)
                .help("New folder (⇧⌘N)")
            Button("Upload", systemImage: "square.and.arrow.up") { chooseUpload() }
                .disabled(workspace.vaultID == nil)
                .help("Upload files or folders to this folder")
            Button("Download", systemImage: "arrow.down.circle") { startDownload(selectedItems) }
                .disabled(selectedItems.isEmpty)
                .help("Download the selection (folders as ZIP)")
            TransfersButton(transfers: workspace.transfers)
            Menu("More", systemImage: "ellipsis.circle") {
                Toggle("Show Hidden Files", isOn: $workspace.showHidden)
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Divider()
                Button("Enclosing Folder") { workspace.goToParent() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(workspace.path.isRoot)
                Button("Recovery History…") { recoveryTarget = selectedItems.first }
                    .disabled(selectedItems.count != 1)
                Button("Show Trash…") { showingTrash = true }
                    .disabled(workspace.vaultID == nil || !hasTrash)
                if let choice = replaceAsking {
                    Toggle("Ask Before an Upload Replaces a File", isOn: Binding(get: { choice.ask }, set: { setAsksBeforeReplacing($0) }))
                    if !choice.ask, !choice.vaults.isEmpty {
                        // Not even where the old content is gone for good.
                        Menu("Never Asked in These Vaults") {
                            ForEach(choice.vaults, id: \.vaultID) { vault in
                                Button("Ask Again in “\(vault.vaultName)”") { setAsksBeforeReplacing(true, in: vault.vaultID) }
                            }
                        }
                    }
                }
                let space = serverSpaceActions(selectedItems)
                if !space.isEmpty {
                    let current = ServerSpaceAction.current(of: selectedItems)
                    Divider()
                    ForEach(space) { action in
                        if let current {
                            Toggle("\(action.title)…", systemImage: action.symbol,
                                   isOn: Binding(get: { action == current }, set: { _ in ask(action, selectedItems) }))
                        } else {
                            Button("\(action.title)…", systemImage: action.symbol) { ask(action, selectedItems) }
                        }
                    }
                }
                Divider()
                Button("Open Vault by ID…") { openingByID = true }
            }
            .help("More")
            Button("Info", systemImage: "sidebar.trailing") { workspace.preferences.toggleInfo() }
                .disabled(infoVault(vaults) == nil)
                .help(infoHelp(vaults))
        }
    }

    /// The current vault by name, and every other vault one click away. Vaults this account can't open are listed
    /// (greyed) so they aren't a mystery; Open Vault by ID… is under More and in Node ▸ Vault.
    private func vaultPicker(_ vaults: VaultChoices) -> some View {
        let current = workspace.vaultID
        let choice = vaults.choices.first { $0.id == current }
        let currentName = filesVaultTitle(vaultID: current, name: workspace.vaultName ?? choice?.name)
        let browsable = vaults.choices.filter { $0.access == .browse }
        let others = vaults.choices.filter { $0.access != .browse }
        let selection = Binding<Int64?>(
            get: { workspace.vaultID },
            set: { id in
                guard let id, let vault = vaults.openable.first(where: { $0.id == id }) else { return }
                workspace.open(vault: vault.id, name: vault.name)
            })
        return Menu {
            Picker("Vault", selection: selection) {
                if current == nil || choice == nil {
                    Text(currentName).tag(current).disabled(true)
                    if !vaults.choices.isEmpty { Divider() }
                }
                ForEach(browsable) { vault in
                    Text(vault.name)
                        .tag(Int64?.some(vault.id))
                        .disabled(!vault.isActive)
                }
                if !others.isEmpty {
                    Section("Can't Open Files") {
                        ForEach(others) { vault in
                            Text("\(vault.name) (\(vault.access == .manageOnly ? "manage only" : "no file access"))")
                                .tag(Int64?.some(vault.id))
                                .disabled(true)
                        }
                    }
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "externaldrive")
                    .accessibilityHidden(true)
                Text(currentName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180)
            }
        }
        .accessibilityLabel("Vault")
        .accessibilityValue(currentName)
        .help(current == nil
              ? "Choose the vault to browse (⌃⌘1 to ⌃⌘9)"
              : "Browsing \(currentName). Choose another vault here or with ⌃⌘1 to ⌃⌘9.")
    }

    #if DEBUG
    /// `-VHDebugFilesPath /Photos`, `-VHDebugFilesView icons|list|columns|gallery`, `-VHDebugFilesSelect <name>`,
    /// `-VHDebugFilesInfo YES`, `-VHDebugTransfers YES`
    /// (DebugSnapshot, with PREVIEW DATA). `-VHDebugFilesChooser YES` stays on the vault chooser instead.
    private func debugSetup() async {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "VHDebugSnapshot") != nil, !defaults.bool(forKey: "VHDebugFilesChooser") else {
            return
        }
        while workspace.vaultID == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        // `-VHDebugFilesVault <id>`: open that vault instead (a locked one shows its identity check in place);
        // `-VHDebugIdentity cancelled` adds the notice a dismissed prompt leaves.
        let vaultID = Int64(defaults.integer(forKey: "VHDebugFilesVault"))
        if vaultID > 0 {
            workspace.open(vault: vaultID, name: PreviewData.vaults.first { $0.id == vaultID }?.name)
        }
        if defaults.string(forKey: "VHDebugIdentity") == "cancelled" {
            model.identityChecks.seed(node.id, notice: IdentityCheckCopy.cancelled)
        }
        if let mode = defaults.string(forKey: "VHDebugFilesView"), let view = FileViewMode(rawValue: mode) {
            workspace.viewMode = view
        }
        // `-VHDebugFilesInfo YES`: the info sidebar open (snapshot preferences are thrown away).
        if defaults.bool(forKey: "VHDebugFilesInfo") { workspace.preferences.setInfoShown(true) }
        if let path = defaults.string(forKey: "VHDebugFilesPath") {
            workspace.navigate(to: VaultPath(normalizing: path))
        }
        // `-VHDebugReplace one|earlier|same|many`: an upload onto taken names (ReplacePreviewData).
        if let scene = defaults.string(forKey: "VHDebugReplace"), let vaultID = workspace.vaultID {
            await ask(ReplacePreviewData.files(scene), vaultID: vaultID, into: workspace.path, folderName: "Photos")
        }
        // `-VHDebugTrash YES`: the vault's trash.
        if defaults.bool(forKey: "VHDebugTrash") { showingTrash = true }
        if let name = defaults.string(forKey: "VHDebugFilesSelect") {
            try? await Task.sleep(for: .milliseconds(600))
            if let item = contents.items.first(where: { $0.name.hasPrefix(name) }) {
                workspace.selection = [item.id]
                if defaults.bool(forKey: "VHDebugRecovery") { recoveryTarget = item }
                // `-VHDebugServerSpaceSheet keep|stopKeeping|free|disk|cloud` (with `-VHDebugFilesVault 3`): that sheet for it.
                if let action = defaults.string(forKey: "VHDebugServerSpaceSheet").flatMap(ServerSpaceAction.init) {
                    ask(action, [item])
                }
            }
        }
        if defaults.bool(forKey: "VHDebugTransfers"), let vaultID = workspace.vaultID {
            try? await Task.sleep(for: .milliseconds(500))
            let folder = FileManager.default.temporaryDirectory.appending(path: "vh-files-debug-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for item in contents.items.filter({ !$0.isDirectory }).prefix(2) {
                workspace.transfers.download(item, vaultID: vaultID, into: folder)
            }
            let source = folder.appending(path: "Upload (preview).bin")
            try? Data(count: 4_000_000).write(to: source)
            workspace.transfers.upload([.init(source: source, relativePath: "Upload (preview).bin", size: 4_000_000)],
                                       vaultID: vaultID, into: workspace.path, folderName: "Photos")
            workspace.transfers.isPanelShown = true
        }
    }
    #endif
}

/// Above the files of a folder that is stored in the cloud, instead of a mark on each of them.
private struct CloudFolderLine: View {
    var body: some View {
        Label("Stored in the cloud. Opening a file downloads it first, and the provider may charge for that.", systemImage: "icloud")
            .font(.callout)
            .foregroundStyle(.fgMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
        Divider().opacity(0.5)
    }
}

/// Menu items that run a closure (the browser's context menus are built per click).
enum ClosureMenuItem {
    static func make(title: String, action: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(Target.run(_:)), keyEquivalent: "")
        item.target = Target.shared
        item.representedObject = Box(action)
        return item
    }

    private final class Box: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
    }

    private final class Target: NSObject {
        static let shared = Target()
        @objc func run(_ sender: NSMenuItem) { (sender.representedObject as? Box)?.action() }
    }
}

/// The daemon's own confirmation question (`needsConfirmation`) for browser actions that run without a sheet.
enum ServerConfirmationPrompt {
    static func ask(_ message: String) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Continue?"
        alert.informativeText = message
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return alert.runModal() == .alertFirstButtonReturn }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}

/// Asks once for the address people open the node's web console at: a download link starts with it, and the node
/// doesn't know it.
enum WebAddressPrompt {
    static func ask(nodeName: String) async -> String? {
        let alert = NSAlert()
        alert.messageText = "What's the web address of \(nodeName)?"
        alert.informativeText = "Download links start with the address you open Vaulthalla's web console at. This Mac remembers it."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "https://vault.example.com"
        alert.accessoryView = field
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let answer: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            answer = await alert.beginSheetModal(for: window)
        } else {
            answer = alert.runModal()
        }
        return answer == .alertFirstButtonReturn ? field.stringValue : nil
    }
}

#if DEBUG
#Preview("Files (preview data)") {
    let model = PreviewSamples.liveModel()
    FilesView(node: PreviewSamples.nodes[1])
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 1100, height: 640)
}
#endif

/// Why Files isn't showing exactly what Finder's Open in Vaulthalla named, above the browser until dismissed.
private struct LinkNoticeBar: View {
    var text: String
    var dismiss: () -> Void

    var body: some View {
        Callout(tone: .info, systemImage: "info.circle") {
            HStack(alignment: .firstTextBaseline) {
                Text(text)
                Spacer(minLength: 8)
                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
