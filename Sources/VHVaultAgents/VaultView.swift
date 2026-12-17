import Foundation
import VHCore
import VHVault
import VHVaultAccess
import VHVaultEngine
import VLRbac

/// One vault's tree, read once for one call, as one AI app may see it. What it sees, whether it may be told a path holds
/// nothing, and what a delete, rename, move or copy carries are vl-rbac's tree rules (`vl_rbac_tree_*`) over this tree
/// (`vl_rbac_tree`) and a judge whose every answer is ``AIAppGrants/decide(_:_:in:path:exists:isDirectory:)``
/// (`vl_rbac_judge`). Seeing takes Lookup on the entry and on every folder above it
/// (`VL_RBAC_SEEING_WITH_ANCESTORS`): an entry inside a hidden folder is hidden too. Nothing here decides; it finds
/// entries and marshals. Used by one thread at a time (its call's).
final class VaultView {
    let client: AgentClient
    let vault: String
    let grants: AIAppGrants
    let tree: DesktopVaultTree
    /// Where the change log stood when `tree` was read.
    let position: EnginePosition
    /// Each folder's names, read once: as stored, and composed (NFC).
    private var names: [String: Names] = [:]
    /// What the tree's callbacks hand back, kept until the next one.
    private let answers = CArena()

    struct Names {
        var exact: [String: String] = [:]
        var composed: [String: String] = [:]
    }

    init(client: AgentClient, vault: String, grants: AIAppGrants, tree: DesktopVaultTree, position: EnginePosition) {
        self.client = client
        self.vault = vault
        self.grants = grants
        self.tree = tree
        self.position = position
    }

    var root: DesktopVaultTree.Item { tree.root }

    func path(_ item: DesktopVaultTree.Item) -> String { tree.path(of: item.uid) }

    /// What a folder change was decided on: a folder's decision covered everything below it.
    func since(_ item: DesktopVaultTree.Item) -> EnginePosition? { item.isDirectory ? position : nil }

    // MARK: finding entries, seen or not

    /// The child of `folder` named `name`, seen or not: the name as stored first, else its other Unicode spelling.
    func child(_ folder: DesktopVaultTree.Item, named name: String) -> DesktopVaultTree.Item? {
        let index = names[folder.uid] ?? {
            var made = Names()
            for c in tree.children(of: folder.uid) {
                if made.exact[c.name] == nil { made.exact[c.name] = c.uid }
                let key = c.name.precomposedStringWithCanonicalMapping
                if made.composed[key] == nil { made.composed[key] = c.uid }
            }
            names[folder.uid] = made
            return made
        }()
        guard let uid = index.exact[name] ?? index.composed[name.precomposedStringWithCanonicalMapping] else { return nil }
        return tree.item(uid)
    }

    /// The entry at a normalized vault path, seen or not; nil when nothing is there (a file is never gone through).
    func item(at path: String) -> DesktopVaultTree.Item? {
        var current = root
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            guard current.isDirectory, let next = child(current, named: String(part)) else { return nil }
            current = next
        }
        return current
    }

    /// Whether `item` is `ancestor` or below it.
    func isWithin(_ item: DesktopVaultTree.Item, _ ancestor: DesktopVaultTree.Item) -> Bool {
        tree.ancestry(of: item.uid).contains { $0.uid == ancestor.uid }
    }

    // MARK: the grants

    /// ``AIAppGrants/decide(_:_:in:path:exists:isDirectory:)``: may the app do `action` at `path`?
    func allowed(_ action: VaultAction, _ path: String, exists: Bool, isDirectory: Bool?) -> Bool {
        grants.decide(client, action, in: vault, path: path, exists: exists, isDirectory: isDirectory).allowed
    }

    // MARK: vl-rbac's tree rules

    /// The entry at `path` when the app sees it.
    func visible(_ path: String) throws(FileHost.Fault) -> DesktopVaultTree.Item? {
        var found = false, isDir = false
        try rules { tree, judge in
            path.withText { p, n in vl_rbac_tree_visible(tree, judge, seeing, p, n, &found, &isDir) }
        }
        guard found else { return nil }
        guard let item = item(at: path) else { throw .unreadable }
        return item
    }

    /// Whether the app sees `item`.
    func sees(_ item: DesktopVaultTree.Item) throws(FileHost.Fault) -> Bool {
        var out = false
        try rules { _, judge in
            path(item).withText { p, n in
                var node = vl_rbac_node(path: p, path_len: n, is_dir: item.isDirectory)
                return vl_rbac_tree_sees(judge, seeing, &node, &out)
            }
        }
        return out
    }

    /// For a path holding nothing the app sees: whether it may be told "not found" (else "denied").
    func mayKnowAbsent(_ path: String) throws(FileHost.Fault) -> Bool {
        var out = false
        try rules { tree, judge in path.withText { p, n in vl_rbac_tree_may_know_absent(tree, judge, seeing, p, n, &out) } }
        return out
    }

    enum Change {
        case delete, rename, move, copy
    }

    /// Whether the app may make `change` of `item` with everything in it (`to`: the new path of a rename, move or copy).
    func may(_ change: Change, _ item: DesktopVaultTree.Item, to: String = "") throws(FileHost.Fault) -> Bool {
        var out = false
        try rules { tree, judge in
            path(item).withText { p, n in
                var node = vl_rbac_node(path: p, path_len: n, is_dir: item.isDirectory)
                return to.withText { t, tn in
                    switch change {
                    case .delete: vl_rbac_tree_may_delete(tree, judge, &node, &out)
                    case .rename: vl_rbac_tree_may_rename(tree, judge, &node, t, tn, &out)
                    case .move: vl_rbac_tree_may_move(tree, judge, &node, t, tn, &out)
                    case .copy: vl_rbac_tree_may_copy(tree, judge, &node, t, tn, &out)
                    }
                }
            }
        }
        return out
    }

    private var seeing: vl_rbac_seeing { vl_rbac_seeing(VL_RBAC_SEEING_WITH_ANCESTORS) }

    /// Runs a vl-rbac call with this view as its tree and its judge.
    private func rules(_ call: (UnsafePointer<vl_rbac_tree>, UnsafePointer<vl_rbac_judge>) -> vl_rbac_status) throws(FileHost.Fault) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        var tree = vl_rbac_tree(context: context, at: Self.at, children: Self.children)
        var judge = vl_rbac_judge(context: context, allows: Self.allows, rules_may_reach: Self.rulesMayReach)
        let status = withExtendedLifetime(self) { call(&tree, &judge) }
        answers.reset()
        // vl-rbac couldn't answer (a fault of this tree's, or a refusal of its own): the call ends as failed.
        guard status == Int32(VL_RBAC_OK) else { throw .unreadable }
    }

    private static func of(_ context: UnsafeMutableRawPointer?) -> VaultView {
        Unmanaged<VaultView>.fromOpaque(context!).takeUnretainedValue()
    }

    private static func text(_ p: UnsafePointer<CChar>?, _ n: Int) -> String {
        guard let p, n > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: p, count: n), as: UTF8.self)
    }

    private static let at: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int,
                                           UnsafeMutablePointer<Bool>?, UnsafeMutablePointer<Bool>?) -> Int32 = {
        context, p, n, found, isDir in
        guard let found, let isDir else { return 1 }
        let item = of(context).item(at: text(p, n))
        found.pointee = item != nil
        isDir.pointee = item?.isDirectory ?? false
        return 0
    }

    /// Every entry of the folder at a path, seen or not, at that path's spelling.
    private static let children: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int,
                                                 UnsafeMutablePointer<UnsafePointer<vl_rbac_node>?>?,
                                                 UnsafeMutablePointer<Int>?) -> Int32 = {
        context, p, n, out, count in
        guard let out, let count else { return 1 }
        let view = of(context)
        view.answers.reset()
        let folder = text(p, n)
        guard let item = view.item(at: folder), item.isDirectory else { return 1 }
        let prefix = folder == "/" ? "/" : folder + "/"
        let nodes = view.tree.children(of: item.uid).map { c in
            let (path, length) = view.answers.cString(prefix + c.name)
            return vl_rbac_node(path: path, path_len: length, is_dir: c.isDirectory)
        }
        out.pointee = view.answers.array(nodes)
        count.pointee = nodes.count
        return 0
    }

    private static let allows: @convention(c) (UnsafeMutableRawPointer?, vl_rbac_fs_action, UnsafePointer<CChar>?, Int, Bool,
                                               Bool, UnsafeMutablePointer<Bool>?) -> Int32 = {
        context, action, p, n, exists, isDir, out in
        guard let out, let name = vl_rbac_fs_action_name(action), let action = VaultAction(rawValue: String(cString: name))
        else { return 1 }
        out.pointee = of(context).allowed(action, text(p, n), exists: exists, isDirectory: isDir)
        return 0
    }

    private static let rulesMayReach: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int,
                                                      UnsafeMutablePointer<Bool>?) -> Int32 = {
        context, p, n, out in
        guard let out else { return 1 }
        let view = of(context)
        out.pointee = view.grants.rulesMayReach(view.client, in: view.vault, path: text(p, n))
        return 0
    }
}
