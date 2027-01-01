import AppKit
import Foundation
import Observation
import Synchronization
import UniformTypeIdentifiers
import VHContract
import VHCore
import VHFinder
import VHNodes
import VHTransport

/// One node's file browser state, kept while the app runs so switching sections (or nodes) and coming back finds the
/// same vault, folder, selection and transfers. Views get it from ``FilesWorkspaces``.
@Observable
final class FilesWorkspace {
    /// Entries copied with ⌘C, pasted with ⌘V (copy) or ⌥⌘V (move) through the node's own commands.
    struct Clipboard: Equatable {
        var vaultID: Int64
        var paths: [VaultPath]
    }

    let nodeID: NodeID
    private(set) var vaultID: Int64?
    private(set) var browserStart: VaultBrowserStart = .automatic
    /// The vault's name as the last listing said it, for the toolbar picker.
    var vaultName: String?
    private(set) var path: VaultPath = .root
    /// Icons, list, columns or gallery: the person's choice, the same on every node and kept across launches.
    var viewMode: FileViewMode {
        get { preferences.viewMode }
        set { preferences.show(newValue) }
    }
    var sort = FileSort()
    var selection: Set<String> = []
    var filter = ""
    var showHidden = false
    var clipboard: Clipboard?
    /// The name to edit when the row is present and its editor can take focus.
    var renameRequest: VaultPath?
    /// A `vaulthalla://files` link (Finder's Open in Vaulthalla) waiting for the node's vault list; Files follows it
    /// (``FilesLinkResolver``) once it is known, the node connected.
    private(set) var pendingLink: FilesLink?
    /// Why Files isn't showing exactly the place the last link named (a vault, folder or file that's gone), until
    /// dismissed or the next navigation.
    var linkNotice: String?

    private(set) var backStack: [Location] = []
    private(set) var forwardStack: [Location] = []

    struct Location: Hashable {
        var vaultID: Int64
        var path: VaultPath
    }

    let transfers: TransferCenter
    let thumbnails: ThumbnailStore
    /// The node's large renders (the gallery's stage, the column preview): a few at a time, never originals.
    let renders: ThumbnailStore
    let quickLook: QuickLookController
    /// The info sidebar's media facts and preview renders, asked for only while it is open.
    let info: FileInfoModel
    let lanes: any FileLaneService
    let preferences: FileBrowserPreferences

    init(nodeID: NodeID, lanes: any FileLaneService, preferences: FileBrowserPreferences) {
        self.nodeID = nodeID
        self.lanes = lanes
        self.preferences = preferences
        transfers = TransferCenter(lanes: lanes)
        thumbnails = ThumbnailStore(lanes: lanes)
        renders = ThumbnailStore(lanes: lanes, capacity: 24)
        quickLook = QuickLookController(lanes: lanes)
        info = FileInfoModel(lanes: lanes)
    }

    // MARK: Navigation

    func open(vault id: Int64, name: String?) {
        guard id != vaultID else { return }
        dropLink()
        if let vaultID { backStack.append(Location(vaultID: vaultID, path: path)) }
        forwardStack.removeAll()
        browserStart = .automatic
        vaultID = id
        vaultName = name
        path = .root
        selection = []
        filter = ""
        renameRequest = nil
        remember(id)
    }

    /// The vault last opened on this node, reopened when Files next shows it (a later launch too) so a node with
    /// several vaults asks which one only once.
    var rememberedVaultID: Int64? {
        (UserDefaults.standard.object(forKey: rememberedVaultKey) as? NSNumber)?.int64Value
    }

    private var rememberedVaultKey: String { "files.lastVault.\(nodeID.rawValue)" }

    private func remember(_ id: Int64) {
        UserDefaults.standard.set(NSNumber(value: id), forKey: rememberedVaultKey)
    }

    func navigate(to folder: VaultPath, selecting child: VaultPath? = nil) {
        guard let vaultID, folder != path else { return }
        dropLink()
        backStack.append(Location(vaultID: vaultID, path: path))
        forwardStack.removeAll()
        path = folder
        renameRequest = nil
        selection = child.map { [$0.rawValue] } ?? []
        filter = ""
    }

    /// ⌘↑: the enclosing folder, with the folder we came from selected.
    func goToParent() {
        guard !path.isRoot else { return }
        navigate(to: path.parent, selecting: path)
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func goBack() {
        guard let previous = backStack.popLast(), let vaultID else { return }
        forwardStack.append(Location(vaultID: vaultID, path: path))
        restore(previous)
    }

    func goForward() {
        guard let next = forwardStack.popLast(), let vaultID else { return }
        backStack.append(Location(vaultID: vaultID, path: path))
        restore(next)
    }

    private func restore(_ location: Location) {
        dropLink()
        let left = path
        let sameVault = location.vaultID == vaultID
        if !sameVault {
            vaultName = nil
            remember(location.vaultID)
        }
        renameRequest = nil
        vaultID = location.vaultID
        path = location.path
        selection = sameVault && location.path.contains(left) && location.path != left
            ? [location.path.appending(left.components[location.path.components.count]).rawValue] : []
    }

    // MARK: Links

    /// A navigation of the person's own supersedes a waiting link and its notice.
    private func dropLink() {
        pendingLink = nil
        linkNotice = nil
    }

    /// Follows `link` when Files next shows this node with its vault list (now, if it does).
    func follow(_ link: FilesLink) {
        pendingLink = link
        linkNotice = nil
    }

    /// The link leads somewhere else than Files.
    func withdraw(_ link: FilesLink) {
        if pendingLink == link { pendingLink = nil }
    }

    /// Where `link` landed (``FilesLinkResolver/land(_:vaults:probe:)``). Ignored when another link replaced it.
    func finish(_ link: FilesLink, at landing: FilesLanding, vaultName: String?) {
        guard pendingLink == link else { return }
        pendingLink = nil
        switch landing.place {
        case .vaultChooser:
            showVaultChooser()
        case .folder(let folder, let selection):
            reveal(vault: link.vault.vaultID, name: vaultName, folder: folder, selecting: selection)
        }
        linkNotice = landing.notice
    }

    /// The vault at `folder` with `children` selected, as one step back can undo.
    private func reveal(vault id: Int64, name: String?, folder: VaultPath, selecting children: [VaultPath]) {
        if id != vaultID {
            open(vault: id, name: name)
        } else if folder != path, let vaultID {
            backStack.append(Location(vaultID: vaultID, path: path))
            forwardStack.removeAll()
        }
        path = folder
        selection = Set(children.map(\.rawValue))
        filter = ""
        renameRequest = nil
    }

    /// An explicit return to the chooser keeps it open, including when only one vault is listed.
    func showVaultChooser() {
        dropLink()
        browserStart = .chooser
        vaultID = nil
        vaultName = nil
        path = .root
        selection = []
        filter = ""
        renameRequest = nil
        backStack.removeAll()
        forwardStack.removeAll()
    }
}

/// The workspaces, one per node, for the app's lifetime. Removing a node drops its workspace with the next lookup.
enum FilesWorkspaces {
    private static var byNode: [NodeID: FilesWorkspace] = [:]
    private static var terminationObserver: (any NSObjectProtocol)?

    /// The view and icon size, shared by every node's browser.
    static let preferences: FileBrowserPreferences = {
        #if DEBUG
        // Snapshots (DebugSnapshot) pick the view with `-VHDebugFilesView` and never change this Mac's saved choice.
        if UserDefaults.standard.string(forKey: "VHDebugSnapshot") != nil {
            let suite = "sh.vaulthalla.app.debug-files"
            let throwaway = UserDefaults(suiteName: suite) ?? .standard
            throwaway.removePersistentDomain(forName: suite)
            return FileBrowserPreferences(defaults: throwaway)
        }
        #endif
        return FileBrowserPreferences()
    }()

    static func workspace(for node: Node, model: AppModel) -> FilesWorkspace {
        if let existing = byNode[node.id] { return existing }
        let lanes: any FileLaneService
        #if DEBUG
        lanes = model.sessions == nil ? PreviewFileLanes() : model.fileLanes(for: node.id)
        #else
        lanes = model.fileLanes(for: node.id)
        #endif
        let made = FilesWorkspace(nodeID: node.id, lanes: lanes, preferences: preferences)
        byNode[node.id] = made
        // Uploads the last run didn't finish carry on where the node left them.
        made.transfers.restorePending()
        observeTermination()
        return made
    }

    /// Quick Look's downloaded copies go when the app quits.
    private static func observeTermination() {
        guard terminationObserver == nil else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                for workspace in byNode.values {
                    // Uploads are suspended, not given up: they resume on the next launch.
                    workspace.transfers.suspendAll()
                    workspace.quickLook.discardCopies()
                }
                QuickLookController.removeAllCopies()
            }
        }
    }
}

// MARK: - Folder contents

/// A folder's entries for display: mapped, filtered and sorted off the main actor (a folder can hold tens of
/// thousands of entries), published together with a generation the AppKit views compare to know when to reload.
@Observable
final class FolderContents {
    private(set) var items: [FileItem] = []
    /// Entries in the folder before filtering.
    private(set) var total = 0
    private(set) var generation = 0
    private(set) var isComputing = false
    private var location: FilesWorkspace.Location?

    @ObservationIgnored private var mapped: (key: ListingKey, items: [FileItem])?
    @ObservationIgnored private var lastInput: Input?
    @ObservationIgnored private var task: Task<Void, Never>?

    struct Input: Equatable {
        var listingKey: ListingKey
        var sort: FileSort
        var filter: String
        var showHidden: Bool
    }

    struct ListingKey: Equatable {
        var vaultID: Int64
        var folder: VaultPath
        var updatedAt: Date
    }

    func shows(vaultID: Int64, folder: VaultPath) -> Bool {
        location == FilesWorkspace.Location(vaultID: vaultID, path: folder)
    }

    /// Recomputes when the listing or how it is shown changed.
    func update(listing: Ws.Fs.Dir.List.Response?, listedAt: Date?, vaultID: Int64, folder: VaultPath,
                sort: FileSort, filter: String, showHidden: Bool) {
        guard let listing, let listedAt else {
            task?.cancel()
            isComputing = false
            mapped = nil
            location = nil
            if !items.isEmpty || total != 0 {
                items = []
                total = 0
                generation += 1
            }
            lastInput = nil
            return
        }
        let key = ListingKey(vaultID: vaultID, folder: folder, updatedAt: listedAt)
        let input = Input(listingKey: key, sort: sort, filter: filter, showHidden: showHidden)
        guard input != lastInput else { return }
        lastInput = input
        let reuse = mapped?.key == key ? mapped?.items : nil
        task?.cancel()
        isComputing = true
        task = Task {
            let computed = await Self.compute(entries: reuse == nil ? listing.files : [], reuse: reuse, folder: folder,
                                              sort: sort, filter: filter, showHidden: showHidden)
            guard !Task.isCancelled else { return }
            mapped = (key, computed.all)
            location = FilesWorkspace.Location(vaultID: vaultID, path: folder)
            items = computed.shown
            total = computed.all.count
            generation += 1
            isComputing = false
        }
    }

    @concurrent
    private static func compute(entries: [WsModel.FsEntry], reuse: [FileItem]?, folder: VaultPath, sort: FileSort,
                                filter: String, showHidden: Bool) async -> (all: [FileItem], shown: [FileItem]) {
        let all = reuse ?? entries.map { FileItem(entry: $0, in: folder, kind: FileKinds.kind) }
        let shown = sort.sorted(FileFilter.apply(all, query: filter, showHidden: showHidden))
        return (all, shown)
    }
}

// MARK: - Kinds and icons

/// The Kind column and icons, from the name's extension (then the node's MIME type) through `UTType`.
nonisolated enum FileKinds {
    private static let cache = Mutex<[String: String]>([:])

    static func type(name: String, mime: String?, isDirectory: Bool) -> UTType {
        if isDirectory { return .folder }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) { return type }
        if let mime, let type = UTType(mimeType: mime) { return type }
        return .data
    }

    static func kind(_ entry: WsModel.FsEntry, isDirectory: Bool) -> String {
        kind(name: entry.name, mime: entry.mimeType?.wrapped, isDirectory: isDirectory,
             isSymlink: entry.type == WsModel.FsEntry.TypeValue.symlink)
    }

    /// The kind of an entry known by its name alone (a Desktop-held vault's: its manifest records no MIME type).
    static func kind(name: String, mime: String? = nil, isDirectory: Bool, isSymlink: Bool) -> String {
        if isDirectory { return "Folder" }
        if isSymlink { return "Symbolic link" }
        let ext = (name as NSString).pathExtension.lowercased()
        let key = ext.isEmpty ? "mime:\(mime ?? "")" : ext
        if let known = cache.withLock({ $0[key] }) { return known }
        let type = type(name: name, mime: mime, isDirectory: false)
        let text = type == .data ? (ext.isEmpty ? "Document" : "\(ext.uppercased()) file")
            : (type.localizedDescription ?? "Document")
        cache.withLock { $0[key] = text }
        return text
    }
}

/// File icons as Finder draws them, cached per type.
enum FileIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for item: FileItem) -> NSImage {
        icon(name: item.name, mime: item.mimeType, isDirectory: item.isDirectory)
    }

    static func icon(name: String, mime: String? = nil, isDirectory: Bool) -> NSImage {
        let type = FileKinds.type(name: name, mime: mime, isDirectory: isDirectory)
        if let cached = cache[type.identifier] { return cached }
        let image = NSWorkspace.shared.icon(for: type)
        cache[type.identifier] = image
        return image
    }
}
