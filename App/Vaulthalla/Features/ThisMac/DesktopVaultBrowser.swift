import AppKit
import SwiftUI
import VHPreview
import VHVault

/// A read-only look at a Desktop-held vault while this app runs its engine (Finder doesn't show it): its folders and
/// files from the tree held in memory (``DesktopVaultTree``), the info sidebar's facts from what the vault knows locally
/// (``DesktopVaultFacts``, listed as the Files sidebar lists them), the previews this Mac kept when the vault's Previews
/// setting allows, and search by name over the whole vault. Nothing here opens, downloads, uploads, renames or deletes.
struct DesktopVaultBrowser: View {
    var desktop: DesktopVaultsModel
    var uid: String

    @Environment(\.dismiss) private var dismiss
    @State private var tree: DesktopVaultTree?
    @State private var loaded = false
    /// Bumped at each read of the tree, so a search runs again over the new one.
    @State private var treeVersion = 0
    /// The open folder; nil: the vault root.
    @State private var folder: String?
    @State private var selection: Set<String> = []
    @State private var query = ""
    @State private var results: DesktopVaultTree.SearchResult?
    @FocusState private var isTableFocused: Bool

    private struct LoadKey: Equatable {
        var revision: UInt64
        var browsable: Bool
    }

    private struct SearchKey: Equatable {
        var query: String
        var version: Int
    }

    private var vaultName: String { desktop.name(uid) ?? "Vault" }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let tree {
                    Rectangle().fill(Color.line).frame(width: 1)
                    let open = folder.flatMap(tree.item) ?? tree.root
                    DesktopVaultInfoPane(desktop: desktop, uid: uid, tree: tree,
                                         selected: rows(tree).filter { selection.contains($0.uid) }, folder: open,
                                         inSearch: searching, vaultName: vaultName)
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 820, idealWidth: 940, minHeight: 520, idealHeight: 620)
        // Read again whenever the engine's change log moves, and when Finder takes the engine or gives it back.
        .task(id: LoadKey(revision: desktop.revision(uid), browsable: desktop.browsable(uid))) { await load() }
        .task(id: SearchKey(query: query, version: treeVersion)) { await search() }
    }

    // MARK: Reading and searching

    private func load() async {
        let read = await desktop.tree(uid)
        guard !Task.isCancelled else { return }
        tree = read
        let isFirst = !loaded
        loaded = true
        treeVersion += 1
        if let folder, read?.item(folder)?.isDirectory != true { self.folder = nil }
        selection = selection.filter { read?.item($0) != nil }
        // The arrows walk the files from the start.
        if isFirst {
            await Task.yield()
            isTableFocused = true
        }
    }

    /// Searches the tree in memory, off the main actor; a newer query (or a newer tree) cancels this one.
    private func search() async {
        guard searching, let tree else {
            results = nil
            return
        }
        // Typing settles first.
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, let found = await tree.searching(query), !Task.isCancelled else { return }
        results = found
        selection = selection.filter { id in found.items.contains { $0.uid == id } }
    }

    private func rows(_ tree: DesktopVaultTree) -> [DesktopVaultTree.Item] {
        if searching { return results?.items ?? [] }
        return tree.children(of: folder ?? tree.rootUID).sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let byName = a.name.localizedStandardCompare(b.name)
            return byName == .orderedSame ? a.uid < b.uid : byName == .orderedAscending
        }
    }

    private func show(folder target: String?, selecting: String? = nil) {
        folder = target == tree?.rootUID ? nil : target
        query = ""
        results = nil
        selection = selecting.map { [$0] } ?? []
    }

    /// Double-click: a folder opens; a search result opens its folder with it selected.
    private func open(_ ids: Set<String>) {
        guard ids.count == 1, let id = ids.first, let tree, let item = tree.item(id) else { return }
        if item.isDirectory {
            show(folder: item.uid)
        } else if searching {
            show(folder: item.parent, selecting: item.uid)
        }
    }

    // MARK: Header and footer

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                if let tree, let folder { show(folder: tree.item(folder)?.parent) }
            } label: {
                Image(systemName: "chevron.left")
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .disabled(folder == nil || searching)
            .help("Enclosing Folder")
            pathBar
            Spacer(minLength: 12)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.fgSubtle)
                TextField("Search This Vault", text: $query)
                    .findField($query)
                    .textFieldStyle(.plain)
                    .disabled(tree == nil)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.fgSubtle)
                        .help("Clear Search")
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .frame(width: 240)
            .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
        }
        .padding(12)
    }

    @ViewBuilder
    private var pathBar: some View {
        if let tree {
            let chain = searching ? [tree.root] : tree.ancestry(of: folder ?? tree.rootUID)
            HStack(spacing: 4) {
                ForEach(Array(chain.enumerated()), id: \.element.uid) { index, item in
                    if index > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.fgSubtle) }
                    Button(item.uid == tree.rootUID ? vaultName : item.name) { show(folder: item.uid) }
                        .buttonStyle(.plain)
                        .fontWeight(index == chain.count - 1 ? .semibold : .regular)
                        .lineLimit(1)
                }
            }
        } else {
            Text(vaultName).fontWeight(.semibold)
        }
    }

    private var footer: some View {
        HStack {
            Text(status).font(.secondaryText).foregroundStyle(.fgSubtle)
            Spacer()
            Text("Read-only here. Names, sizes and dates come from the vault's own records on this Mac.")
                .font(.secondaryText).foregroundStyle(.fgSubtle)
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding(12)
    }

    private var status: String {
        guard let tree else { return "" }
        if searching {
            guard let results else { return "Searching\u{2026}" }
            if results.isTruncated {
                return "Showing \(results.items.count.formatted()) of \(results.total.formatted()) matches. Type more to narrow it."
            }
            return results.total == 1 ? "1 match" : "\(results.total.formatted()) matches"
        }
        let n = tree.children(of: folder ?? tree.rootUID).count
        return n == 1 ? "1 item" : "\(n.formatted()) items"
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if !loaded {
            ProgressView("Reading the vault\u{2026}").controlSize(.small)
        } else if let tree {
            let shown = rows(tree)
            if searching, results == nil {
                ProgressView().controlSize(.small)
            } else if shown.isEmpty {
                EmptyState(searching ? "No Matches" : "Empty Folder",
                           systemImage: searching ? "magnifyingglass" : "folder",
                           message: searching ? "No file or folder in this vault has a name containing that." : nil)
            } else {
                table(shown, in: tree)
            }
        } else if desktop.holds(uid), !desktop.browsable(uid) {
            EmptyState("Shown in Finder", systemImage: "macwindow",
                       message: "While Finder shows this vault, Finder runs it: browse and search it there (Get Info shows its details). Turn off Show in Finder to browse it here.")
        } else {
            EmptyState("Not Open Yet", systemImage: "folder.badge.questionmark",
                       message: "This Mac hasn't opened the vault yet. It opens once its storage has been reached; its files show here then.")
        }
    }

    private func table(_ shown: [DesktopVaultTree.Item], in tree: DesktopVaultTree) -> some View {
        Table(shown, selection: $selection) {
            TableColumn("Name") { item in
                HStack(spacing: 6) {
                    Image(nsImage: FileIcons.icon(name: item.name, isDirectory: item.isDirectory))
                        .resizable()
                        .frame(width: 16, height: 16)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        if searching {
                            Text(tree.path(of: item.parent ?? tree.rootUID))
                                .font(.secondaryText).foregroundStyle(.fgSubtle).lineLimit(1).truncationMode(.head)
                        }
                    }
                }
            }
            .width(min: 150)
            TableColumn("Date Modified") { item in
                Text(item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "--").foregroundStyle(.fgSubtle)
            }
            .width(min: 124, ideal: 152)
            TableColumn("Size") { item in
                Text(item.isDirectory ? "--" : item.size.map { Format.bytes(Int64(clamping: $0)) } ?? "--")
                    .foregroundStyle(.fgSubtle)
            }
            .width(min: 68, ideal: 72)
            TableColumn("Kind") { item in
                Text(DesktopVaultInfoPane.kind(item)).foregroundStyle(.fgSubtle).lineLimit(1)
            }
            .width(min: 90, ideal: 100)
        }
        .font(.secondaryText)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .vaulthallaSelection(selection)
        .scrollContentBackground(.hidden)
        .focused($isTableFocused)
        .contextMenu(forSelectionType: String.self) { _ in
            EmptyView()
        } primaryAction: { ids in
            open(ids)
        }
    }
}

/// The browser's info sidebar: the kept preview (or the type's icon) and the facts the vault records about the
/// selection, or the open folder when nothing is selected. The Files sidebar's layout and fact list.
private struct DesktopVaultInfoPane: View {
    var desktop: DesktopVaultsModel
    var uid: String
    var tree: DesktopVaultTree
    var selected: [DesktopVaultTree.Item]
    var folder: DesktopVaultTree.Item
    var inSearch: Bool
    var vaultName: String

    @State private var preview: NSImage?

    static let width: CGFloat = FileInfoLayout.standardWidth

    static func kind(_ item: DesktopVaultTree.Item) -> String {
        FileKinds.kind(name: item.name, isDirectory: item.isDirectory, isSymlink: item.kind == .symlink)
    }

    /// The one item described: the selection's, or the open folder.
    private var subject: DesktopVaultTree.Item? {
        switch selected.count {
        case 0: folder
        case 1: selected[0]
        default: nil
        }
    }

    private var facts: [FileInfoFact] {
        if let subject {
            return DesktopVaultFacts.item(subject, in: tree, kind: Self.kind(subject), vault: vaultName)
        }
        return DesktopVaultFacts.selection(selected, in: tree, folder: inSearch ? nil : tree.path(of: folder.uid),
                                           vault: vaultName)
    }

    /// The file whose kept preview is wanted: one selected file with a content version.
    private var previewKey: String? {
        guard let subject, subject.kind == .file, let generation = subject.generation else { return nil }
        return subject.uid + "\u{1F}" + generation
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                previewView
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.groupTitle)
                        .foregroundStyle(.fg)
                        .lineLimit(3)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .lineLimit(1)
                }
                ShareInspectorSection("Information") { FileInfoFactList(facts: facts) }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .background(.surface1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Info")
        .task(id: previewKey) { await loadPreview() }
    }

    private func loadPreview() async {
        preview = nil
        guard previewKey != nil, let subject else { return }
        let pixels = FileInfoLayout.previewPixels(width: Double(Self.width))
        let data = await desktop.keptThumbnail(uid, file: subject, pixels: pixels)
        guard !Task.isCancelled else { return }
        preview = data.flatMap(NSImage.init(data:))
    }

    private var title: String {
        guard let subject else { return selected.count == 1 ? "1 item" : "\(selected.count.formatted()) items" }
        return subject.uid == tree.rootUID ? vaultName : subject.name
    }

    private var subtitle: String {
        guard let subject else { return inSearch ? "Search results" : "Selected" }
        if selected.isEmpty { return "Nothing selected" }
        return Self.kind(subject)
    }

    @ViewBuilder
    private var previewView: some View {
        Group {
            if let preview {
                Image(nsImage: preview)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(.line)
                    }
            } else if let subject {
                Image(nsImage: FileIcons.icon(name: subject.name, isDirectory: subject.isDirectory))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 96, height: 96)
            } else {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(.fgSubtle)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 240)
        .accessibilityHidden(true)
    }
}
