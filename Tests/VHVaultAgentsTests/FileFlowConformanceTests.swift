import Foundation
import Synchronization
import Testing
import VHCore
import VHVaultKeys
@testable import VHVaultAccess
@testable import VHVaultAgents
@testable import VHVaultEngine

/// Worth: catches this Mac answering an AI app's file tools differently from vaulthalla-server: vl-mcp's conformance
/// table (`conformance/fs_flow.json` of the pinned source, kept by tools/mcp/build-vlmcp.sh beside the framework), each
/// case run through ``ThisMacTools``' own entry point on a real engine (in-memory bucket), decided by the grants with
/// vl-rbac. As docs/server-integration.md maps a case: the app's role is `full` (every permission offered here), and
/// each rule is a deny folder rule on exactly that path.
@Suite struct FileFlowConformanceTests {
    static let table = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "build/vlmcp/conformance/fs_flow.json")

    /// Cases this host doesn't run, and why.
    enum Skip: String, CaseIterable {
        case seeing = "the server's seeing (an entry inside a hidden folder is seen)"
        case number = "names a vault by number: this Mac's vaults have none"
        case unsupported = "a vault holding no files these tools reach: this Mac holds none"
        case links = "a copy that copies links: this Mac's refuses them"
        case injected = "an operation refusing in a way this Mac's engine has no refusal for (no_space)"
    }

    @Test func everyCaseOfTheTable() async throws {
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: Self.table))
        #expect(json["format"] == "vl-mcp.conformance/v1")
        let cases = try #require(json["cases"]?.arrayValue)
        var skipped: [Skip: Int] = [:]
        var passed = 0
        for c in cases {
            let name = c["name"]?.stringValue ?? "?"
            if let why = Self.skip(c) {
                skipped[why, default: 0] += 1
                continue
            }
            let verdict = try await Self.run(c)
            #expect(verdict == c["expect"]?.stringValue, "\(name)")
            if verdict == c["expect"]?.stringValue { passed += 1 }
        }
        // What runs and what doesn't is part of the answer: a new case that is skipped must be looked at.
        #expect(passed + skipped.values.reduce(0, +) == cases.count)
        #expect(skipped == [.seeing: 1, .number: 2, .unsupported: 1, .links: 1, .injected: 2], "\(skipped)")
        print("fs_flow.json: \(passed) passed, \(skipped.values.reduce(0, +)) skipped (\(skipped.map { "\($0.value) \($0.key)" }))")
    }

    static func vaultsOf(_ c: JSONValue) -> [JSONValue] {
        c["vaults"]?.arrayValue ?? [["number": 1, "uid": "vault-1", "name": "docs"]]
    }

    static func skip(_ c: JSONValue) -> Skip? {
        if c["seeing"] == "entry_alone" { return .seeing }
        if case .integer(let n)? = c["arguments"]?["vault"], vaultsOf(c).contains(where: { $0["number"] == .integer(n) }) {
            return .number
        }
        if vaultsOf(c).contains(where: { $0["open"] == "unsupported" }) { return .unsupported }
        if c["links"] == "copied" { return .links }
        if let inject = c["inject"], ConformanceEngine.failure(inject["refusal"]?.stringValue ?? "") == nil { return .injected }
        return nil
    }

    /// The case's verdict: "done", or "<refusal>@<at>".
    static func run(_ c: JSONValue) async throws -> String {
        let grants = AIAppGrants(store: AccessStore(items: MemoryAccountItemStore()))
        let source = TestSource()
        var kinds: [String: String] = ["/": "folder"]
        var first: (uid: String, vault: TestVault)?
        for (i, v) in vaultsOf(c).enumerated() {
            let uid = v["uid"]?.stringValue ?? "vault-\(i + 1)"
            let made = try TestVault(name: v["name"]?.stringValue ?? "")
            source.lock.withLock {
                source.kept.append(made)
                source.vaults.append(HeldVault(uid: uid, name: made.name, inFinder: false))
            }
            try grants.setRole(.basic("full"), for: .codex, on: uid)
            if v["open"] == "unavailable" { continue }
            if first == nil {
                // The case's tree, in its first vault: folders and files in the engine, links laid over its answers.
                var links: [VaultEntry] = []
                for node in c["tree"]?.arrayValue ?? [] {
                    let path = node["path"]?.stringValue ?? "", kind = node["kind"]?.stringValue ?? ""
                    kinds[path] = kind
                    let parent = try made.uid(at: String(path[..<path.lastIndex(of: "/")!]))
                    let name = String(path[path.index(after: path.lastIndex(of: "/")!)...])
                    switch kind {
                    case "folder": _ = try made.vault.mkdir(parent: parent, name: name)
                    case "file": try made.vault.write(Data((node["data"]?.stringValue ?? "").utf8), parent: parent, name: name)
                    default:
                        links.append(VaultEntry(uid: "link-\(links.count)", kind: .symlink, parent: parent, name: name, trashed: false,
                                                size: nil, mode: 0, keyVersion: 0, mtime: nil, generation: nil, target: "/etc",
                                                objectSize: nil, versionID: nil, versions: []))
                    }
                }
                let inject = c["inject"].map { ($0["op"]?.stringValue ?? "", $0["refusal"]?.stringValue ?? "") }
                source.lock.withLock { source.engines[uid] = ConformanceEngine(inner: made.access, links: links, inject: inject) }
                first = (uid, made)
            } else {
                source.lock.withLock { source.engines[uid] = made.access }
            }
        }
        if let (uid, _) = first {
            var rules: [PathOverride] = []
            for rule in c["deny"]?.arrayValue ?? [] {
                let path = rule["path"]?.stringValue ?? ""
                rules += permissions(rule["action"]?.stringValue ?? "", folder: kinds[path] == "folder").map {
                    PathOverride(permission: $0, glob: path, effect: .deny)
                }
            }
            for path in c["hide"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
                let hidden = kinds[path] == "folder" ? ["vault.fs.directories.list"] : ["vault.fs.files.preview", "vault.fs.files.download"]
                rules += hidden.map { PathOverride(permission: $0, glob: path, effect: .deny) }
            }
            try grants.setOverrides(rules, for: .codex, on: uid)
        }
        // $version:<path> is that file's version here.
        var arguments = c["arguments"] ?? [:]
        if case .object(var object) = arguments {
            for (key, value) in object {
                guard let text = value.stringValue, text.hasPrefix("$version:"), let vault = first?.vault else { continue }
                object[key] = .string(try vault.entry(at: String(text.dropFirst("$version:".count))).generation ?? "")
            }
            arguments = .object(object)
        }
        let tools = ThisMacTools(grants: grants, source: source, isPaused: { false })
        let called = await tools.call(c["tool"]?.stringValue ?? "", arguments, client: .codex)
        guard let outcome = called.outcome else { return "finished: \(called.result.text)" }
        return outcome.refusal == "done" ? "done" : "\(outcome.refusal)@\(outcome.at)"
    }

    /// A rule's permissions by the kind at its path (docs/server-integration.md, section 4).
    static func permissions(_ action: String, folder: Bool) -> [String] {
        switch action {
        case "list", "touch": ["vault.fs.directories.\(action)"]
        case "preview", "overwrite": ["vault.fs.files.\(action)"]
        case "read": ["vault.fs.files.download"]
        case "write": ["vault.fs.files.upload"]
        default: ["vault.fs.\(folder ? "directories" : "files").\(action)"]
        }
    }
}

/// A real engine with the case's links laid over its tree (the engine makes none) and the case's one injected refusal:
/// the first request of that operation fails as the refusal says, before reaching the engine.
final class ConformanceEngine: VaultEngineAccess, @unchecked Sendable {
    let inner: any VaultEngineAccess
    let links: [VaultEntry]
    let inject: (op: String, refusal: String)?
    private let fired = Mutex(false)

    init(inner: any VaultEngineAccess, links: [VaultEntry], inject: (String, String)?) {
        self.inner = inner
        self.links = links
        self.inject = inject
    }

    /// The engine's failure a refusal comes from; nil when it has none.
    static func failure(_ refusal: String) -> EngineOpFailure? {
        switch refusal {
        case "unavailable": .unavailable("not here now")
        case "read_only": .engine(status: VaultStatus.writerFloor, name: "writer_floor")
        case "not_found": .engine(status: VaultStatus.notFound, name: "not_found")
        case "changed": .changed
        case "exists": .engine(status: VaultStatus.nameExists, name: "name_exists")
        default: nil
        }
    }

    static func op(_ request: EngineRequest) -> String {
        switch request {
        case .position, .snapshot: "tree"
        case .read: "read"
        case .write(_, _, let replacing, _, _, _, _): replacing == nil ? "create" : "replace"
        case .mkdir: "mkdir"
        case .rename: "rename"
        case .move: "move"
        case .copyFile: "copy"
        case .trash: "remove"
        }
    }

    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        if let inject, Self.op(request) == inject.op, !fired.withLock({ let was = $0; $0 = true; return was }),
           let failure = Self.failure(inject.refusal) {
            throw failure
        }
        switch request {
        case .snapshot:
            guard case .entries(let root, let entries, let g, let r) = try await inner.perform(request) else { throw .changed }
            return .entries(root: root, entries: entries + links, generation: g, revision: r)
        case .trash(let uid, _, _) where links.contains { $0.uid == uid }:
            return .done
        default:
            return try await inner.perform(request)
        }
    }
}

extension TestVault {
    /// The live entry at a vault path.
    func entry(at path: String) throws -> VaultEntry {
        var current = try #require(try vault.stat(root))
        for part in path.split(separator: "/") {
            current = try #require(try vault.list(current.uid).first { $0.name == part && !$0.trashed })
        }
        return current
    }

    func uid(at path: String) throws -> String { path.isEmpty ? root : try entry(at: path).uid }
}
