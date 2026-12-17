import Foundation
import VHCore
import VHVault
import VHVaultAccess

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
    private var seenCache: [String: Bool] = [:]

    init(client: AgentClient, vault: String, grants: AIAppGrants, tree: DesktopVaultTree) {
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

    /// The entry at `path` when the app sees it; nil when nothing is there or it is hidden (the same answer). A link
    /// is never followed: a path through one finds nothing.
    func find(_ path: String) -> DesktopVaultTree.Item? {
        guard let parts = Self.components(path) else { return nil }
        var current = root
        for part in parts {
            guard current.isDirectory, let next = child(current, named: part), sees(next) else { return nil }
            current = next
        }
        return current
    }

    /// Where a new entry at `path` would go: its folder (seen) and its name; nil when the folder isn't there or is
    /// hidden, or the path names no new entry (the top of the vault).
    func slot(_ path: String) -> (folder: DesktopVaultTree.Item, name: String)? {
        guard let parts = Self.components(path), let name = parts.last, Self.validName(name) else { return nil }
        guard let folder = find("/" + parts.dropLast().joined(separator: "/")), folder.isDirectory else { return nil }
        return (folder, name)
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
                         modified: item.mtime, version: item.kind == .file ? item.generation : nil, target: item.target)
    }

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).precomposedStringWithCanonicalMapping
    }
}
