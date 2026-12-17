import Foundation
import Synchronization
import Testing
import VHAgentWire
import VHCore
@testable import VHVaultAccess
@testable import VHVaultAgents
@testable import VHVaultEngine

/// Worth: catches an AI app doing through this Mac what its grants don't allow, learning that something it may not see
/// exists (by words, bytes or counts), changing a file blind, deleting without the person's confirmation, or working
/// while the app is locked. Every call goes over the app's real socket to the real tools, deciding with vl-rbac on a
/// real engine (in-memory bucket).
@Suite struct ThisMacToolsTests {
    static let files: [String: String] = [
        "docs/a.txt": "alpha", "docs/b.txt": "bravo", "readme.md": "hello",
        "work/ok.txt": "fine", "work/private/secret.txt": "the secret", "work/private/sub/deep.txt": "deeper",
    ]

    func setUp(role: String? = "manager", app: AgentClient = .codex) throws -> (Harness, TestVault) {
        let h = try Harness()
        let v = try TestVault(name: "Notes")
        try v.add(Self.files)
        h.source.add(v)
        if let role { try h.grants.setRole(.basic(role), for: app, on: v.uid) }
        return (h, v)
    }

    /// The folder rules that keep an app out of /work/private, as the owner's page makes them.
    func keepOut(_ h: Harness, _ v: TestVault, app: AgentClient = .codex) throws {
        var rules: [PathOverride] = []
        for glob in ["/work/private", "/work/private/**"] {
            for p in ["vault.fs.directories.list", "vault.fs.files.preview", "vault.fs.files.download"] {
                rules.append(PathOverride(permission: p, glob: glob, effect: .deny))
            }
        }
        try h.grants.setOverrides(rules, for: app, on: v.uid)
    }

    // MARK: offered tools per role

    @Test(arguments: [
        ("guest", ["vaults_accessible_list", "fs_list"]),
        ("reader", ["vaults_accessible_list", "fs_list", "fs_read", "fs_copy"]),
        ("contributor", ["vaults_accessible_list", "fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_copy"]),
        ("editor", ["vaults_accessible_list", "fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_rename", "fs_copy"]),
        ("manager", ["vaults_accessible_list", "fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_rename", "fs_delete", "fs_copy"]),
    ])
    func eachBasicRoleOffersItsTools(_ role: String, _ expected: [String]) async throws {
        let (h, _) = try setUp(role: role)
        #expect(try await h.toolNames() == expected)
        // Another app with no grant gets nothing.
        #expect(try await h.toolNames(.claudeCode).isEmpty)
    }

    @Test func noGrantOrAGrantTurnedOffOffersNothing() async throws {
        let (h, v) = try setUp(role: nil)
        #expect(try await h.toolNames().isEmpty)
        try h.grants.setRole(.basic("reader"), for: .codex, on: v.uid)
        #expect(!(try await h.toolNames()).isEmpty)
        try h.grants.setEnabled(false, for: .codex, on: v.uid)
        #expect(try await h.toolNames().isEmpty)
        let result = try await h.call("fs_list", ["vault": .string(v.uid), "path": "/"])
        #expect(result["isError"] == true)
    }

    // MARK: each tool, allowed and refused

    @Test func aReaderReadsAndChangesNothing() async throws {
        let (h, v) = try setUp(role: "reader")
        let list = try await h.body("fs_list", ["vault": "Notes", "path": "/docs"])
        #expect(list.names == ["a.txt", "b.txt"])
        let read = try await h.body("fs_read", ["vault": .string(v.uid), "path": "/docs/a.txt"])
        #expect(read["data"] == "alpha")
        #expect(read["encoding"] == "text")
        for (tool, args) in [
            ("fs_write", ["vault": "Notes", "path": "/new.txt", "data": "x"] as JSONValue),
            ("fs_mkdir", ["vault": "Notes", "path": "/new"]),
            ("fs_rename", ["vault": "Notes", "path": "/readme.md", "to": "/r.md"]),
            ("fs_delete", ["vault": "Notes", "path": "/readme.md", "confirm": ["destructive": true]]),
        ] {
            let result = try await h.call(tool, args)
            #expect(result["isError"] == true, "\(tool) must be refused to a reader")
        }
        // Reader holds Copy but not Write: a copy needs creating at the destination too.
        let copy = try await h.call("fs_copy", ["vault": "Notes", "path": "/readme.md", "to": "/r.md"])
        #expect(copy.refusalCode == "denied")
        #expect(copy.text == "fs_copy refused (denied): Codex may not copy this there.")
        #expect(v.changes.withLock { $0 } == 0)
    }

    @Test func aContributorAddsAndReplacesOnlyWhatItRead() async throws {
        let (h, _) = try setUp(role: "contributor")
        let made = try await h.body("fs_write", ["vault": "Notes", "path": "/docs/c.txt", "data": "charlie"])
        #expect(made["entry"]?["path"] == "/docs/c.txt")
        #expect(try await h.body("fs_mkdir", ["vault": "Notes", "path": "/docs/sub"])["entry"]?["kind"] == "folder")

        // Writing where a file is: never blind.
        let blind = try await h.call("fs_write", ["vault": "Notes", "path": "/docs/a.txt", "data": "x"])
        #expect(blind.refusalCode == "exists")
        let read = try await h.body("fs_read", ["vault": "Notes", "path": "/docs/a.txt"])
        let version = try #require(read["version"]?.stringValue)
        let replaced = try await h.body("fs_write", ["vault": "Notes", "path": "/docs/a.txt", "data": "ALPHA",
                                                     "replace_version": .string(version)])
        #expect(replaced["entry"]?["version"] != .string(version))
        // The version read before is stale now.
        let stale = try await h.call("fs_write", ["vault": "Notes", "path": "/docs/a.txt", "data": "again",
                                                  "replace_version": .string(version)])
        #expect(stale.refusalCode == "changed")
        #expect(try await h.body("fs_read", ["vault": "Notes", "path": "/docs/a.txt"])["data"] == "ALPHA")
        // A copy needs Copy, Read and creating there: a contributor has them.
        _ = try await h.body("fs_copy", ["vault": "Notes", "path": "/docs", "to": "/docs-copy"])
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/docs-copy"]).names == ["a.txt", "b.txt", "c.txt", "sub"])
        // Renaming isn't a contributor's.
        #expect(!(try await h.toolNames()).contains("fs_rename"))
    }

    @Test func anEditorRenamesAndMovesButDoesNotDelete() async throws {
        let (h, _) = try setUp(role: "editor")
        _ = try await h.body("fs_rename", ["vault": "Notes", "path": "/readme.md", "to": "/README.md"])
        _ = try await h.body("fs_rename", ["vault": "Notes", "path": "/README.md", "to": "/docs/README.md"])
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/docs"]).names == ["a.txt", "b.txt", "README.md"])
        // Never replaces.
        let onto = try await h.call("fs_rename", ["vault": "Notes", "path": "/docs/a.txt", "to": "/docs/b.txt"])
        #expect(onto.refusalCode == "exists")
        let into = try await h.call("fs_rename", ["vault": "Notes", "path": "/docs", "to": "/docs/inner"])
        #expect(into.refusalCode == "unsupported")
        let delete = try await h.call("fs_delete", ["vault": "Notes", "path": "/docs/a.txt", "confirm": ["destructive": true]])
        #expect(delete["isError"] == true)
    }

    @Test func aDeleteNeedsThePersonsConfirmationAndGoesToTheTrash() async throws {
        let (h, v) = try setUp(role: "manager")
        let ask = try await h.call("fs_delete", ["vault": "Notes", "path": "/docs/a.txt"])
        #expect(ask["isError"] == true)
        #expect(ask["structuredContent"]?["needs_confirmation"] == "destructive")
        #expect(ask["structuredContent"]?["confirm_options"] == ["destructive"])
        #expect(ask["structuredContent"]?["how_to_confirm"]?.stringValue?.contains("\"confirm\": {\"destructive\": true}") == true)
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/docs"]).names == ["a.txt", "b.txt"])

        _ = try await h.body("fs_delete", ["vault": "Notes", "path": "/docs/a.txt", "confirm": ["destructive": true]])
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/docs"]).names == ["b.txt"])
        #expect(try v.vault.trash().contains { $0.name == "a.txt" })

        let full = try await h.call("fs_delete", ["vault": "Notes", "path": "/docs", "confirm": ["destructive": true]])
        #expect(full.refusalCode == "not_empty")
        _ = try await h.body("fs_delete", ["vault": "Notes", "path": "/docs", "recursive": true, "confirm": ["destructive": true]])
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/"]).names == ["readme.md", "work"])
        #expect(v.changes.withLock { $0 } == 2)
    }

    @Test func readsTakeRangesAndBinaryComesAsBase64() async throws {
        let (h, v) = try setUp(role: "reader")
        try v.vault.write(Data([0, 1, 2, 255, 254]), parent: v.root, name: "blob.bin")
        let bin = try await h.body("fs_read", ["vault": "Notes", "path": "/blob.bin"])
        #expect(bin["encoding"] == "base64")
        #expect(bin["data"] == .string(Data([0, 1, 2, 255, 254]).base64EncodedString()))
        let part = try await h.body("fs_read", ["vault": "Notes", "path": "/docs/b.txt", "offset": 1, "length": 3])
        #expect(part["data"] == "rav")
        #expect(part["eof"] == false)
        let tooLong = try await h.call("fs_read", ["vault": "Notes", "path": "/docs/b.txt", "length": 2_000_000])
        #expect(tooLong["isError"] == true)
        let unknown = try await h.call("fs_read", ["vault": "Notes", "path": "/docs/b.txt", "follow": true])
        #expect(unknown.text == "unknown argument 'follow' for fs_read")
    }

    @Test func listsPageSearchAndShowOneFile() async throws {
        let (h, _) = try setUp(role: "reader")
        let first = try await h.body("fs_list", ["vault": "Notes", "path": "/", "limit": 2])
        #expect(first.names == ["docs", "readme.md"])
        #expect(first["total"] == 3)
        let next = try await h.body("fs_list", ["vault": "Notes", "path": "/", "limit": 2, "cursor": first["cursor"]!])
        #expect(next.names == ["work"])
        #expect(next["cursor"] == nil)
        let found = try await h.body("fs_list", ["vault": "Notes", "path": "/", "search": "TXT"])
        #expect(found["total"] == 5)
        let one = try await h.body("fs_list", ["vault": "Notes", "path": "/docs/a.txt"])
        #expect(one.names == ["a.txt"])
        #expect(one["entries"]?.arrayValue?.first?["version"]?.stringValue != nil)
    }

    // MARK: the two cases the owner named

    @Test func anAppWithOneVaultAndNotAnother() async throws {
        let (h, notes) = try setUp(role: "manager")
        let finance = try TestVault(name: "Finance")
        try finance.add(["q3.txt": "numbers"])
        h.source.add(finance)

        let vaults = try await h.body("vaults_accessible_list", [:])["vaults"]?.arrayValue ?? []
        #expect(vaults.map { $0["name"] } == ["Notes"])
        #expect(vaults.first?["vault_uid"] == .string(notes.uid))
        #expect(vaults.first?["browse"] == true)

        // By uid, by name, or a vault that doesn't exist: the same words, byte for byte.
        let byUID = try await h.call("fs_read", ["vault": .string(finance.uid), "path": "/q3.txt"])
        let byName = try await h.call("fs_read", ["vault": "Finance", "path": "/q3.txt"])
        let none = try await h.call("fs_read", ["vault": "Nonexistent", "path": "/q3.txt"])
        #expect(Harness.bytes(byUID) == Harness.bytes(none))
        #expect(Harness.bytes(byName) == Harness.bytes(none))
        #expect(none.refusalCode == "not_found")
        // Writing there does nothing either.
        let write = try await h.call("fs_write", ["vault": .string(finance.uid), "path": "/x.txt", "data": "x"])
        #expect(write.refusalCode == "not_found")
        #expect(try finance.vault.list(finance.root).map(\.name) == ["q3.txt"])
    }

    @Test func anAppKeptOutOfAFolderSeesNothingOfIt() async throws {
        let (h, v) = try setUp(role: "manager")
        try keepOut(h, v)
        let missing = { (tool: String, args: JSONValue) async throws -> Data in Harness.bytes(try await h.call(tool, args)) }

        // List: the folder isn't there, and nothing counts it.
        let work = try await h.body("fs_list", ["vault": "Notes", "path": "/work"])
        #expect(work.names == ["ok.txt"])
        #expect(work["total"] == 1)
        #expect(try await missing("fs_list", ["vault": "Notes", "path": "/work/private"])
            == (try await missing("fs_list", ["vault": "Notes", "path": "/work/nothing"])))
        let search = try await h.body("fs_list", ["vault": "Notes", "path": "/", "search": "secret"])
        #expect(search["total"] == 0)

        // Read inside: as missing.
        #expect(try await missing("fs_read", ["vault": "Notes", "path": "/work/private/secret.txt"])
            == (try await missing("fs_read", ["vault": "Notes", "path": "/work/nothing/secret.txt"])))
        // Write into: as missing.
        #expect(try await missing("fs_write", ["vault": "Notes", "path": "/work/private/new.txt", "data": "x"])
            == (try await missing("fs_write", ["vault": "Notes", "path": "/work/nothing/new.txt", "data": "x"])))
        // Move in, move out, copy out: as missing.
        #expect(try await missing("fs_rename", ["vault": "Notes", "path": "/docs/a.txt", "to": "/work/private/a.txt"])
            == (try await missing("fs_rename", ["vault": "Notes", "path": "/docs/a.txt", "to": "/work/nothing/a.txt"])))
        #expect(try await missing("fs_rename", ["vault": "Notes", "path": "/work/private/secret.txt", "to": "/docs/s.txt"])
            == (try await missing("fs_rename", ["vault": "Notes", "path": "/work/nothing/secret.txt", "to": "/docs/s.txt"])))
        #expect(try await missing("fs_copy", ["vault": "Notes", "path": "/work/private/secret.txt", "to": "/docs/s.txt"])
            == (try await missing("fs_copy", ["vault": "Notes", "path": "/work/nothing/secret.txt", "to": "/docs/s.txt"])))
        #expect(try await missing("fs_delete", ["vault": "Notes", "path": "/work/private", "recursive": true, "confirm": ["destructive": true]])
            == (try await missing("fs_delete", ["vault": "Notes", "path": "/work/nothing", "recursive": true, "confirm": ["destructive": true]])))

        // Recursive operations above it: refused, in the words any refusal of that folder has, naming nothing inside.
        let delete = try await h.call("fs_delete", ["vault": "Notes", "path": "/work", "recursive": true, "confirm": ["destructive": true]])
        #expect(delete.text == "fs_delete refused (denied): Codex may not delete this.")
        let move = try await h.call("fs_rename", ["vault": "Notes", "path": "/work", "to": "/docs/work"])
        #expect(move.text == "fs_rename refused (denied): Codex may not move this there.")
        let rename = try await h.call("fs_rename", ["vault": "Notes", "path": "/work", "to": "/job"])
        #expect(rename.text == "fs_rename refused (denied): Codex may not rename this.")
        let copy = try await h.call("fs_copy", ["vault": "Notes", "path": "/work", "to": "/work-copy"])
        #expect(copy.text == "fs_copy refused (denied): Codex may not copy this there.")
        for result in [delete, move, rename, copy] {
            #expect(!result.text.contains("private") && !result.text.contains("secret") && !result.text.contains("**"))
        }

        // Nothing inside changed, and what the app may still do outside it works.
        #expect(try v.vault.list(v.root).count == 3)
        _ = try await h.body("fs_write", ["vault": "Notes", "path": "/work/new.txt", "data": "fine"])
        _ = try await h.body("fs_rename", ["vault": "Notes", "path": "/work/ok.txt", "to": "/docs/ok.txt"])
    }

    // MARK: changes under the app

    @Test func grantsChangedBetweenListingAndActing() async throws {
        let (h, v) = try setUp(role: "manager")
        #expect(try await h.toolNames().contains("fs_write"))
        try h.grants.setRole(.basic("reader"), for: .codex, on: v.uid)
        let write = try await h.call("fs_write", ["vault": "Notes", "path": "/later.txt", "data": "x"])
        #expect(write["isError"] == true)
        try h.grants.setRole(nil, for: .codex, on: v.uid)
        let read = try await h.call("fs_read", ["vault": "Notes", "path": "/readme.md"])
        #expect(read["isError"] == true)
        #expect(v.changes.withLock { $0 } == 0)
    }

    @Test func aChangeBetweenDecidingAndActingDoesNothing() async throws {
        let (h, v) = try setUp(role: "manager")
        // An engine that, right before acting, sees the file renamed (Finder, another Mac's sync).
        let racing = RacingEngine(inner: v.access) { try? v.vault.rename(try! v.vault.list(v.root).first { $0.name == "readme.md" }!.uid, to: "moved.md") }
        h.source.lock.withLock { h.source.engines[v.uid] = racing }
        let result = try await h.call("fs_delete", ["vault": "Notes", "path": "/readme.md", "confirm": ["destructive": true]])
        #expect(result.refusalCode == "changed")
        #expect(try v.vault.list(v.root).contains { $0.name == "moved.md" && !$0.trashed })
    }

    @Test func linksAreShownAndNeverFollowed() async throws {
        let h = try Harness()
        let link = VaultEntry(uid: "l", kind: .symlink, parent: "r", name: "out", trashed: false, size: nil, mode: 0, keyVersion: 0,
                              mtime: nil, generation: nil, target: "/etc", objectSize: nil, versionID: nil, versions: [])
        let root = VaultEntry(uid: "r", kind: .directory, parent: nil, name: "", trashed: false, size: nil, mode: 0, keyVersion: 0,
                              mtime: nil, generation: nil, target: nil, objectSize: nil, versionID: nil, versions: [])
        h.source.lock.withLock {
            h.source.vaults = [HeldVault(uid: "v1", name: "Links", inFinder: false)]
            h.source.engines["v1"] = FixedEngine(root: "r", entries: [root, link])
        }
        try h.grants.setRole(.basic("manager"), for: .codex, on: "v1")
        let list = try await h.body("fs_list", ["vault": "Links", "path": "/"])
        #expect(list["entries"]?.arrayValue?.first?["kind"] == "link")
        #expect(list["entries"]?.arrayValue?.first?["target"] == "/etc")
        #expect(try await h.call("fs_read", ["vault": "Links", "path": "/out"]).refusalCode == "unsupported")
        #expect(try await h.call("fs_list", ["vault": "Links", "path": "/out/passwd"]).refusalCode == "not_found")
        #expect(try await h.call("fs_read", ["vault": "Links", "path": "/../etc/passwd"]).refusalCode == "not_found")
    }

    // MARK: the lock, the client, the wire

    @Test func lockedOrUnknownGetsNothing() async throws {
        let (h, _) = try setUp(role: "manager")
        h.paused.withLock { $0 = true }
        let locked = try await h.answer(AgentRequest(client: .codex, method: .list))
        #expect(locked.reason == .paused)
        #expect(locked.tools == nil)
        h.paused.withLock { $0 = false }
        var stranger = AgentRequest(client: .codex, method: .list)
        stranger.client = "some-other-app"
        #expect(try await h.answer(stranger).reason == .unknownClient)
    }

    @Test func oversizeWritesAndConcurrentRequests() async throws {
        let (h, _) = try setUp(role: "manager")
        let big = Data(count: SwiftFileTools.writeCap + 1).base64EncodedString()
        let tooBig = try await h.call("fs_write", ["vault": "Notes", "path": "/big.bin", "data": .string(big), "encoding": "base64"])
        #expect(tooBig.refusalCode == "too_large")
        try await withThrowingTaskGroup(of: JSONValue.self) { group in
            for _ in 0 ..< 6 {
                group.addTask { try await h.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt"]) }
            }
            for try await result in group { #expect(result["isError"] == false) }
        }
    }
}

/// Runs `before` right before the first change it is asked to make, then passes everything on.
final class RacingEngine: VaultEngineAccess, @unchecked Sendable {
    let inner: any VaultEngineAccess
    let before: () -> Void
    private let fired = Mutex(false)

    init(inner: any VaultEngineAccess, before: @escaping () -> Void) {
        self.inner = inner
        self.before = before
    }

    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        if request.isChange, !fired.withLock({ let was = $0; $0 = true; return was }) { before() }
        return try await inner.perform(request)
    }
}

/// A tree of the test's own, read-only.
struct FixedEngine: VaultEngineAccess {
    let root: String
    let entries: [VaultEntry]

    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        switch request {
        case .position: .position(generation: 1, revision: 1)
        case .snapshot: .entries(root: root, entries: entries, generation: 1, revision: 1)
        default: throw .unavailable("read-only test tree")
        }
    }
}

/// What the app's Finder path does, without XPC: each request encoded as it crosses, served by the code the File
/// Provider extension runs on its own engine, the answer decoded.
struct ExtensionLikeEngine: VaultEngineAccess {
    let vault: Vault

    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        let (data, _) = await VaultEngineService.serve(VaultEngineService.encode(request), on: vault)
        return try VaultEngineService.decode(data).get()
    }
}

/// Worth: catches the requests and answers that cross to the File Provider extension (a Finder-shown vault) losing or
/// changing anything on the way, or the extension's side acting without the checks the app's side has.
@Suite struct FinderShownVaultTests {
    @Test func aFinderShownVaultWorksThroughTheExtensionsService() async throws {
        let h = try Harness()
        let v = try TestVault(name: "Shown")
        try v.add(["docs/a.txt": "alpha", "work/private/secret.txt": "s"])
        h.source.lock.withLock {
            h.source.kept.append(v)
            h.source.vaults = [HeldVault(uid: v.uid, name: v.name, inFinder: true)]
            h.source.engines[v.uid] = ExtensionLikeEngine(vault: v.vault)
        }
        try h.grants.setRole(.basic("manager"), for: .codex, on: v.uid)
        #expect(try await h.body("vaults_accessible_list", [:])["vaults"]?.arrayValue?.first?["in_finder"] == true)
        let read = try await h.body("fs_read", ["vault": "Shown", "path": "/docs/a.txt"])
        #expect(read["data"] == "alpha")
        _ = try await h.body("fs_write", ["vault": "Shown", "path": "/docs/a.txt", "data": "ALPHA",
                                          "replace_version": read["version"]!])
        _ = try await h.body("fs_rename", ["vault": "Shown", "path": "/docs/a.txt", "to": "/a.txt"])
        #expect(try await h.body("fs_read", ["vault": "Shown", "path": "/a.txt"])["data"] == "ALPHA")
        // The extension's side re-checks too: a place that moved is refused there.
        let stale: Result<EngineAnswer, EngineOpFailure> = await ExtensionLikeEngine(vault: v.vault).result(
            .trash(uid: "nope", expect: [EnginePlace(uid: "nope", path: "/x")]))
        #expect(stale == .failure(.changed))
        #expect(VaultEngineService.decode(Data("junk".utf8)) == .failure(.unavailable("Finder's side of this vault answered something Vaulthalla can't read.")))
    }
}

extension VaultEngineAccess {
    func result(_ request: EngineRequest) async -> Result<EngineAnswer, EngineOpFailure> {
        do throws(EngineOpFailure) { return .success(try await perform(request)) } catch { return .failure(error) }
    }
}
