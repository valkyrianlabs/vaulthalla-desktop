import Foundation
import Testing

/// The split between this Mac's own vault space and the node space (design/lite-node.md), read from Package.swift, the
/// package's sources and the app's This Mac folder. Desktop is a lite server: its vaults, their keys and their access
/// are its own. A paired server that agrees may host one of them only as an opaque backing (ciphertext, no usable keys),
/// this Mac's choice per vault, made in the local space through a store adapter the node space only carries.
/// So nothing this Mac's vaults link may depend on the node space, and nothing they link may spawn a process, link
/// Sparkle or AppKit, or reach outside the app's container, so a later sandboxed target (Mac App Store, iPhone) can link
/// them.
///
/// Steps 2 and 3 of design/lite-node.md removed the last edges that broke the first rule, so both exception lists are
/// empty, and they stay so: an exception that no longer exists fails the test until it is deleted here.
@Suite struct SpaceBoundaryTests {
    enum Space: String {
        /// This Mac's own vaults: the lite server.
        case thisMac
        /// Linked by both spaces, and by this Mac's vaults: must stay clear of the node space too.
        case shared
        /// Paired servers and everything Desktop does on them as a client.
        case nodes
        /// The directly distributed app only (they spawn helpers): never linked by this Mac's vaults or a sandboxed target.
        case appOnly
        /// What the app composes from both spaces (the Home dashboard): it may see both, and no module of either links it.
        case composition
    }

    /// Every library target in Package.swift, by space. A new target fails ``everyTargetHasASpace()`` until it is placed.
    static let spaces: [String: Space] = [
        "VHVaultKeys": .thisMac, "VHVaultEngine": .thisMac, "VHVault": .thisMac,
        // AI apps' roles and grants on this Mac's vaults, decided by vl-rbac (design/lite-node.md, "Access: one owner").
        "VHVaultAccess": .thisMac,
        // AI apps' tools on this Mac's vaults, served by the app (part B): decided by VHVaultAccess, run on the engine.
        "VHVaultAgents": .thisMac,
        // The local wire between the MCP bridge and the app: both spaces link it (the bridge in the node space, the
        // app's service in this Mac's), so it is shared and stays clear of either.
        "VHAgentWire": .shared,
        // Recovery formats, the account key's formats and the Vaulthalla Cloud client: a backing and recovery custody for
        // this Mac's vaults, and the account's view of servers. None of them reaches a node itself.
        "VHCore": .shared, "VHRecovery": .shared, "VHKeykit": .shared, "VHCloud": .shared,
        "VHReports": .shared, "VHAppLock": .shared, "VHPageLayout": .shared,
        // The preview contract (thumbnail sizes, the info sidebar's facts and size): both spaces' browsers. The File
        // Provider replica seam: VHFinder builds on it for a server's vaults, VHVaultEngine for this Mac's.
        "VHPreview": .shared, "VHReplica": .shared,
        "VHContract": .nodes, "VHTransport": .nodes, "VHIdentity": .nodes, "VHNodes": .nodes, "VHFinder": .nodes,
        "VHLockbox": .nodes, "VHKeyBackup": .nodes, "VHMCP": .nodes,
        "VHOnePassword": .appOnly, "VHAgents": .appOnly,
        "VHHome": .composition,
        // The GPU-drawn realm and header art: values in, pixels out. Knows neither space, uses AppKit, linked by the app only.
        "VHFlow": .composition,
    ]

    struct Edge: Hashable, CustomStringConvertible {
        var from: String
        var to: String
        init(_ from: String, _ to: String) { self.from = from; self.to = to }
        var description: String { "\(from) -> \(to)" }
    }

    /// The known exceptions: Package.swift edges from this Mac's space into the node space, each with what it is for
    /// and the step (design/lite-node.md, "Steps left") that removes it. Never add one.
    static let exceptions: [Edge: String] = [:]

    /// Files of the app's This Mac space that import a node-space module, and why. Never add one.
    static let appExceptions: [String: Set<String>] = [:]

    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    struct Manifest {
        var deps: [String: [String]] = [:]
        var paths: [String: String] = [:]
    }

    static func manifest() throws -> Manifest {
        let text = try String(contentsOf: root.appending(path: "Package.swift"), encoding: .utf8)
        var m = Manifest()
        let target = try Regex(#"\.target\(\s*name:\s*"(\w+)"(?:,\s*dependencies:\s*\[([^\]]*)\])?(?:,\s*path:\s*"([^"]+)")?"#)
        let quoted = try Regex(#""(\w+)""#)
        for match in text.matches(of: target) {
            let name = String(match.output[1].substring!)
            let list = match.output[2].substring.map { String($0) } ?? ""
            m.deps[name] = list.matches(of: quoted).map { String($0.output[1].substring!) }
            m.paths[name] = match.output[3].substring.map { String($0) } ?? "Sources/\(name)"
        }
        return m
    }

    /// Everything `start` links, following every edge except `skipping`.
    static func closure(_ start: String, _ deps: [String: [String]], skipping: Set<Edge> = []) -> Set<String> {
        var seen: Set<String> = [], queue = [start]
        while let t = queue.popLast() {
            for d in deps[t] ?? [] where !skipping.contains(Edge(t, d)) && seen.insert(d).inserted { queue.append(d) }
        }
        return seen
    }

    /// The Swift files under `path` (relative to the repository), each with its lines that aren't comments.
    static func sources(_ path: String) throws -> [(name: String, code: String)] {
        let dir = root.appending(path: path)
        guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return try walk.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.map { url in
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            return (url.lastPathComponent, lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n"))
        }
    }

    /// The modules a file imports.
    struct Imports {
        let line = try! Regex(#"^\s*(?:@\w+\s+)*(?:public\s+|package\s+|internal\s+|fileprivate\s+|private\s+)?import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?(\w+)"#)
        func callAsFunction(_ code: String) -> Set<String> {
            // Only lines that can be imports reach the (slow) Regex.
            Set(code.split(separator: "\n").filter { $0.contains("import ") }.compactMap { l in
                l.prefixMatch(of: line).map { String($0.output[1].substring!) }
            })
        }
    }

    /// What a sandboxed target can't link: spawning a process, Sparkle, AppKit (an iPhone target), paths outside the
    /// app's container.
    struct SandboxProblems {
        /// Plain substrings (Swift's Regex over every file took half a second).
        let markers: [([String], String)] = [
            (["Process()", "posix_spawn", "NSTask", "fork()", "execv"], "spawns a process"),
            (["import Sparkle"], "imports Sparkle"),
            (["import AppKit", "import Cocoa"], "imports AppKit"),
            (["homeDirectoryForCurrentUser", "NSHomeDirectory(", "\"~/", "\"/Users/", "\"/Applications/"], "names a path outside the container"),
        ]
        func callAsFunction(_ code: String) -> [String] {
            markers.filter { needles, _ in needles.contains { code.contains($0) } }.map(\.1)
        }
    }

    static func space(_ name: String) -> Space? { spaces[name] }

    static func isLocal(_ name: String) -> Bool { spaces[name] == .thisMac || spaces[name] == .shared }

    static func isForbidden(_ name: String) -> Bool {
        spaces[name] == .nodes || spaces[name] == .appOnly || spaces[name] == .composition
    }

    // MARK: the graph

    /// Worth: catches a new module that nobody placed in a space (the rule would silently not cover it), or a stale
    /// entry for a module that is gone.
    @Test func everyTargetHasASpace() throws {
        let m = try Self.manifest()
        #expect(Set(m.deps.keys) == Set(Self.spaces.keys), "unplaced: \(Set(m.deps.keys).subtracting(Self.spaces.keys)), gone: \(Set(Self.spaces.keys).subtracting(m.deps.keys))")
    }

    /// Worth: catches a local-vault module that gains a dependency on the node space or on an app-only module, directly
    /// or through anything it links. The known exceptions are the only edges skipped.
    @Test func thisMacsVaultsLinkNothingFromTheNodeSpace() throws {
        let m = try Self.manifest()
        let skipped = Set(Self.exceptions.keys)
        for name in m.deps.keys.sorted() where Self.isLocal(name) {
            let reached = Self.closure(name, m.deps, skipping: skipped).filter(Self.isForbidden)
            #expect(reached.isEmpty, "\(name) links \(reached.sorted()) (design/lite-node.md: this Mac's vaults never depend on the node space)")
        }
    }

    /// Worth: keeps the exceptions shrinking: one that was removed from Package.swift fails here until it is deleted
    /// from the list, and a new edge into the node space is never covered by an old exception.
    @Test func everyExceptionStillExistsAndIsTheOnlyWayIn() throws {
        let m = try Self.manifest()
        for edge in Self.exceptions.keys {
            #expect(m.deps[edge.from]?.contains(edge.to) == true, "\(edge) is gone: delete it from SpaceBoundaryTests.exceptions")
            #expect(Self.isLocal(edge.from) && Self.isForbidden(edge.to), "\(edge) isn't an edge into the node space")
        }
        let direct = m.deps.flatMap { from, to in to.map { Edge(from, $0) } }.filter { Self.isLocal($0.from) && Self.isForbidden($0.to) }
        #expect(Set(direct) == Set(Self.exceptions.keys))
    }

    /// Worth: catches an import of a node-space module that Package.swift doesn't show (a module reached through another
    /// dependency), which would put the dependency back without a new edge.
    @Test func theSourcesImportOnlyWhatTheGraphAllows() throws {
        let m = try Self.manifest(), imports = Imports()
        for name in m.deps.keys.sorted() where Self.isLocal(name) {
            for file in try Self.sources(m.paths[name]!) {
                for module in imports(file.code) where Self.isForbidden(module) {
                    #expect(Self.exceptions[Edge(name, module)] != nil, "\(name)/\(file.name) imports \(module)")
                }
            }
        }
    }

    /// Worth: catches a module of either space that starts linking the app's composition (the Home dashboard), which
    /// would carry both spaces into it: only the app links a composition module.
    @Test func noModuleLinksTheAppsComposition() throws {
        let m = try Self.manifest()
        // The composition itself may be made of parts: VHHome turns what the app holds into VHFlow's plain values.
        for (name, deps) in m.deps.sorted(by: { $0.key < $1.key }) where Self.space(name) != .composition {
            let composed = deps.filter { Self.space($0) == .composition }
            #expect(composed.isEmpty, "\(name) links \(composed.sorted()): only the app composes both spaces")
        }
    }

    /// Worth: catches the MCP bridge starting to link this Mac's vault modules (the engine, the vaults, the grants):
    /// it carries requests to the app, which alone holds keys, engines and grants and decides (design/lite-node.md).
    @Test func theBridgeLinksNoVaultEngineOrGrants() throws {
        let m = try Self.manifest()
        for name in ["VHMCP"] {
            let reached = Self.closure(name, m.deps).union(m.deps[name] ?? [])
            let forbidden = reached.intersection(["VHVaultEngine", "VHVault", "VHVaultAccess", "VHVaultAgents", "VLRbac", "VLVaultfmt"])
            #expect(forbidden.isEmpty, "\(name) links \(forbidden.sorted()): the bridge carries, the app enforces")
        }
        #expect(m.deps["VHMCP"]?.contains("VHAgentWire") == true)
    }

    // MARK: a later sandboxed target

    /// Worth: catches a module this Mac's vaults link, or anything it links, that spawns a process, imports Sparkle or
    /// AppKit, or names a path outside the app's container: a Mac App Store or iPhone target couldn't link it.
    @Test func whatThisMacsVaultsLinkIsSandboxLinkable() throws {
        let m = try Self.manifest(), sandboxProblems = SandboxProblems()
        let skipped = Set(Self.exceptions.keys)
        var linked: Set<String> = []
        for name in m.deps.keys where Self.isLocal(name) {
            linked.insert(name)
            linked.formUnion(Self.closure(name, m.deps, skipping: skipped))
        }
        for name in linked.sorted() {
            guard let path = m.paths[name] else { continue }  // a binary target (VLKeykit, VLVaultfmt): C, checked in its repository
            for file in try Self.sources(path) {
                let problems = sandboxProblems(file.code)
                #expect(problems.isEmpty, "\(name)/\(file.name) \(problems.joined(separator: ", "))")
            }
        }
    }

    /// Worth: catches a checker that finds nothing (a regex that stopped matching): it must see the helpers the app-only
    /// modules spawn, the import that brings the node space in, and how far the exceptions reach today.
    @Test func theCheckersSeeWhatIsThere() throws {
        let m = try Self.manifest(), imports = Imports(), sandboxProblems = SandboxProblems()
        let spawns = try Self.sources(m.paths["VHOnePassword"]!).flatMap { sandboxProblems($0.code) }
        #expect(spawns.contains("spawns a process"))
        #expect(sandboxProblems("import Sparkle\nimport AppKit\nlet p = NSHomeDirectory()") ==
            ["imports Sparkle", "imports AppKit", "names a path outside the container"])
        #expect(imports("@preconcurrency public import VHNodes\nimport struct VHTransport.VaultLanes\n// import VHMCP") ==
            ["VHNodes", "VHTransport"])
        // The closure follows every edge: the node half of Finder reaches the node space and the 1Password helper, and
        // this Mac's vaults reach the shared replica seam and the preview contract.
        #expect(Self.closure("VHFinder", m.deps).isSuperset(of: ["VHNodes", "VHTransport", "VHOnePassword", "VHReplica"]))
        #expect(Self.closure("VHVault", m.deps).isSuperset(of: ["VHVaultEngine", "VHReplica", "VHPreview", "VLVaultfmt"]))
    }

    // MARK: the app's This Mac space

    /// Worth: catches the shared role editor (Features/RoleEditing: the permission catalog, matrix and override editor
    /// both spaces use) taking a node-space type, which would keep This Mac's AI app roles from using it.
    @Test func theSharedRoleEditorImportsNoNodeModule() throws {
        let files = try Self.sources("App/Vaulthalla/Features/RoleEditing"), imports = Imports()
        #expect(!files.isEmpty)
        for file in files {
            let forbidden = imports(file.code).filter(Self.isForbidden)
            #expect(forbidden.isEmpty, "RoleEditing/\(file.name) imports \(forbidden.sorted())")
        }
    }

    /// Worth: catches the app's This Mac pages reaching into the node space beyond the named files (the app composes both
    /// spaces, but these pages are the local space's own).
    @Test func theAppsThisMacPagesImportNoNodeModule() throws {
        let files = try Self.sources("App/Vaulthalla/Features/ThisMac"), imports = Imports()
        #expect(!files.isEmpty)
        for file in files {
            let forbidden = imports(file.code).filter(Self.isForbidden)
            #expect(forbidden.isSubset(of: Self.appExceptions[file.name] ?? []), "ThisMac/\(file.name) imports \(forbidden.sorted())")
        }
        for (name, modules) in Self.appExceptions {
            let file = try #require(files.first { $0.name == name }, "\(name) is gone: delete it from appExceptions")
            #expect(imports(file.code).isSuperset(of: modules), "\(name) no longer imports \(modules.sorted()): shrink appExceptions")
        }
    }
}
