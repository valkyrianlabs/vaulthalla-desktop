import Foundation
import VHCore
import VHVault
import VHVaultAccess
import VHVaultEngine

/// One vault's tree as one AI app may see it, for one request: every answer here goes through ``AIAppGrants/decide``.
///
/// **Seeing.** An entry is seen when the app may look it up (vl-rbac's Lookup) and so is every folder above it: an
/// entry inside a hidden folder is hidden too. Anything not seen is, to the app, not there: ``find(_:)`` answers nil
/// for it exactly as for a path nothing is at, and listings, searches and counts leave it out.
final class VaultView {
    let client: AgentClient
    let vault: String
    let grants: AIAppGrants
    let tree: DesktopVaultTree
    /// Where the change log stood when `tree` was read.
    let position: EnginePosition
    private var seenCache: [String: Bool] = [:]

    init(client: AgentClient, vault: String, grants: AIAppGrants, tree: DesktopVaultTree, position: EnginePosition) {
        self.position = position
        self.client = client
        self.vault = vault
        self.grants = grants
        self.tree = tree
    }

    var root: DesktopVaultTree.Item { tree.root }

    func path(_ item: DesktopVaultTree.Item) -> String { tree.path(of: item.uid) }

    func allowed(_ action: VaultAction, _ path: String, exists: Bool, isDirectory: Bool) -> Bool {
        grants.decide(client, action, in: vault, path: path, exists: exists, isDirectory: isDirectory).allowed
    }

    /// Whether the app sees `item`: Lookup on it and on every folder above it (the root is always seen).
    func sees(_ item: DesktopVaultTree.Item) -> Bool {
        if item.uid == tree.rootUID { return true }
        if let known = seenCache[item.uid] { return known }
        var answer = false
        if let parent = item.parent.flatMap(tree.item), sees(parent) {
            answer = allowed(.lookup, path(item), exists: true, isDirectory: item.isDirectory)
        }
        seenCache[item.uid] = answer
        return answer
    }

    /// Whether `item` (at `old`) would be more readable at `new`: listing a folder, reading or previewing a file. A move,
    /// rename or copy that would is refused, so a folder rule can't be shed by carrying what it covers elsewhere.
    func opensReading(_ item: DesktopVaultTree.Item, from old: String, to new: String) -> Bool {
        let reading: [VaultAction] = item.isDirectory ? [.list] : [.download, .preview]
        return reading.contains {
            allowed($0, new, exists: true, isDirectory: item.isDirectory) && !allowed($0, old, exists: true, isDirectory: item.isDirectory)
        }
    }

    /// What a change of `item` as a whole was decided on: a folder's decision covered everything below it.
    func since(_ item: DesktopVaultTree.Item) -> EnginePosition? { item.isDirectory ? position : nil }

    /// A vault path's components; nil for one that can't name anything ("." or "..", an empty name in the middle is
    /// skipped as "//" is).
    static func components(_ path: String) -> [String]? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.contains(where: { $0 == "." || $0 == ".." || $0.contains("\u{0}") }) { return nil }
        return parts
    }

    static func same(_ a: String, _ b: String) -> Bool {
        a == b || a.precomposedStringWithCanonicalMapping == b.precomposedStringWithCanonicalMapping
    }

    /// The child of `folder` named `name`, seen or not.
    func child(_ folder: DesktopVaultTree.Item, named name: String) -> DesktopVaultTree.Item? {
        let children = tree.children(of: folder.uid)
        return children.first { $0.name == name } ?? children.first { Self.same($0.name, name) }
    }

    /// Where a path leads, for the app: what is there, nothing it may see, or a file standing where a folder should be.
    enum Found {
        case entry(DesktopVaultTree.Item)
        /// Nothing there, or nothing the app may see: the same.
        case none
        /// A seen file (or link) where the path needs a folder; never followed.
        case throughFile
    }

    /// What is at `path` when the app sees it and every folder on the way. A link is never followed.
    func locate(_ path: String) -> Found {
        guard let parts = Self.components(path) else { return .none }
        var current = root
        for part in parts {
            guard current.isDirectory else { return .throughFile }
            guard let next = child(current, named: part), sees(next) else { return .none }
            current = next
        }
        return .entry(current)
    }

    /// The entry at `path` when the app sees it; nil when nothing is there, it is hidden, or a file is in the way.
    func find(_ path: String) -> DesktopVaultTree.Item? {
        if case .entry(let item) = locate(path) { return item }
        return nil
    }

    /// Where a new entry at `path` would go: its folder (seen) and its name; a refusal about that folder otherwise.
    func slot(_ path: String) -> Result<(folder: DesktopVaultTree.Item, name: String), SlotProblem> {
        guard let parts = Self.components(path), let name = parts.last, Self.validName(name) else { return .failure(.noFolder) }
        switch locate("/" + parts.dropLast().joined(separator: "/")) {
        case .entry(let folder) where folder.isDirectory: return .success((folder, name))
        case .entry, .throughFile: return .failure(.notFolder)
        case .none: return .failure(.noFolder)
        }
    }

    enum SlotProblem: Error {
        case noFolder, notFolder
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." && !name.contains("/")
            && !name.contains("\u{0}")
    }

    /// The seen entries of a folder, ordered by name as Finder orders them.
    func children(_ folder: DesktopVaultTree.Item) -> [DesktopVaultTree.Item] {
        tree.children(of: folder.uid).filter(sees).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Everything below `item`, seen or not, parents before their children.
    func descendants(_ item: DesktopVaultTree.Item) -> [DesktopVaultTree.Item] {
        var out: [DesktopVaultTree.Item] = []
        var queue = [item]
        var next = 0
        while next < queue.count {
            let folder = queue[next]
            next += 1
            guard folder.isDirectory else { continue }
            for c in tree.children(of: folder.uid) {
                out.append(c)
                queue.append(c)
            }
        }
        return out
    }

    /// Whether `item` is `ancestor` or below it.
    func isWithin(_ item: DesktopVaultTree.Item, _ ancestor: DesktopVaultTree.Item) -> Bool {
        tree.ancestry(of: item.uid).contains { $0.uid == ancestor.uid }
    }

    func entry(_ item: DesktopVaultTree.Item) -> FileEntry {
        let kind: FileEntry.Kind = switch item.kind {
        case .directory: .folder
        case .symlink: .link
        default: .file
        }
        return FileEntry(name: item.uid == tree.rootUID ? "" : item.name, path: path(item), kind: kind, size: item.size,
                         modified: item.modified.map { Int64($0.timeIntervalSince1970) },
                         version: item.kind == .file ? item.generation ?? "" : "")
    }
}
