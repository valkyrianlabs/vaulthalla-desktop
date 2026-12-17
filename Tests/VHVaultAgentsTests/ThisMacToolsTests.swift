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
        ("reader", ["vaults_accessible_list", "fs_list", "fs_read"]),
        ("contributor", ["vaults_accessible_list", "fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_copy"]),
        ("editor", ["vaults_accessible_list", "fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_copy", "fs_rename"]),
        ("manager", ["vaults_accessible_list", "fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_copy", "fs_rename", "fs_delete"]),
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
        #expect(read["encoding"] == "utf-8")
        for (tool, args) in [
            ("fs_write", ["vault": "Notes", "path": "/new.txt", "data": "x"] as JSONValue),
            ("fs_mkdir", ["vault": "Notes", "path": "/new"]),
            ("fs_rename", ["vault": "Notes", "path": "/readme.md", "to": "/r.md"]),
            ("fs_delete", ["vault": "Notes", "path": "/readme.md", "confirm": ["destructive": true]]),
        ] {
            let result = try await h.call(tool, args)
            #expect(result["isError"] == true, "\(tool) must be refused to a reader")
        }
        // Reader holds Copy but can create nothing, so it isn't offered the copy tool; calling it anyway does nothing.
        let copy = try await h.call("fs_copy", ["vault": "Notes", "path": "/readme.md", "to": "/r.md"])
        #expect(copy["isError"] == true)
        #expect(v.changes.withLock { $0 } == 0)
    }

    @Test func aContributorAddsAndReplacesOnlyWhatItRead() async throws {
        let (h, _) = try setUp(role: "contributor")
        let made = try await h.body("fs_write", ["vault": "Notes", "path": "/docs/c.txt", "data": "charlie"])
        #expect(made["done"] == "created")
        #expect(try await h.body("fs_mkdir", ["vault": "Notes", "path": "/docs/sub"])["done"] == "created")
        // Missing folders aren't made.
        #expect(try await h.call("fs_write", ["vault": "Notes", "path": "/no/such/c.txt", "data": "x"]).refusalCode == "not_found")

        // Writing where a file is: never blind.
        let blind = try await h.call("fs_write", ["vault": "Notes", "path": "/docs/a.txt", "data": "x"])
        #expect(blind.refusalCode == "exists")
        let read = try await h.body("fs_read", ["vault": "Notes", "path": "/docs/a.txt"])
        let version = try #require(read["version"]?.stringValue)
        let replaced = try await h.body("fs_write", ["vault": "Notes", "path": "/docs/a.txt", "data": "ALPHA",
                                                     "replace_version": .string(version)])
        #expect(replaced["done"] == "replaced")
        #expect(replaced["version"] != .string(version))
        // The version read before is stale now.
        let stale = try await h.call("fs_write", ["vault": "Notes", "path": "/docs/a.txt", "data": "again",
                                                  "replace_version": .string(version)])
        #expect(stale.refusalCode == "changed")
        #expect(try await h.body("fs_read", ["vault": "Notes", "path": "/docs/a.txt"])["data"] == "ALPHA")
        // A folder isn't a file.
        #expect(try await h.call("fs_write", ["vault": "Notes", "path": "/docs", "data": "x"]).refusalCode == "is_folder")
        // A copy needs Copy, Read and creating there: a contributor has them.
        _ = try await h.body("fs_copy", ["vault": "Notes", "path": "/docs", "to": "/docs-copy"])
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/docs-copy"]).names == ["a.txt", "b.txt", "c.txt", "sub"])
        #expect(try await h.body("fs_read", ["vault": "Notes", "path": "/docs-copy/a.txt"])["data"] == "ALPHA")
        #expect(!(try await h.toolNames()).contains("fs_rename"))
    }

    @Test func anEditorRenamesAndMovesButDoesNotDelete() async throws {
        let (h, _) = try setUp(role: "editor")
        #expect(try await h.body("fs_rename", ["vault": "Notes", "path": "/readme.md", "to": "/README.md"])["done"] == "renamed")
        #expect(try await h.body("fs_rename", ["vault": "Notes", "path": "/README.md", "to": "/docs/README.md"])["done"] == "moved")
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/docs"]).names == ["a.txt", "b.txt", "README.md"])
        // Never replaces; never into itself.
        #expect(try await h.call("fs_rename", ["vault": "Notes", "path": "/docs/a.txt", "to": "/docs/b.txt"]).refusalCode == "exists")
        // The library refuses a path into itself before the app runs anything.
        #expect(try await h.call("fs_rename", ["vault": "Notes", "path": "/docs", "to": "/docs/inner"]).text.contains("into itself"))
        #expect(try await h.call("fs_copy", ["vault": "Notes", "path": "/docs", "to": "/docs/inner"]).text.contains("into itself"))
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

        let done = try await h.body("fs_delete", ["vault": "Notes", "path": "/docs/a.txt", "confirm": ["destructive": true]])
        #expect(done["trashed"] == true)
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
        #expect(part["more"] == true)
        #expect(try await h.call("fs_read", ["vault": "Notes", "path": "/docs/b.txt", "length": 2_000_000])["isError"] == true)
        #expect(try await h.call("fs_read", ["vault": "Notes", "path": "/docs/b.txt", "follow": true])["isError"] == true)
        #expect(try await h.call("fs_read", ["vault": "Notes", "path": "/docs"]).refusalCode == "is_folder")
        #expect(try await h.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt/x"]).refusalCode == "not_folder")
        #expect(try await h.call("fs_read", ["vault": "Notes", "path": "/docs/../readme.md"])["isError"] == true)
    }

    @Test func listsPageSearchAndShowOneFile() async throws {
        let (h, _) = try setUp(role: "reader")
        let first = try await h.body("fs_list", ["vault": "Notes", "path": "/", "limit": 2])
        #expect(first.names == ["docs", "readme.md"])
        #expect(first["more"] == true)
        let next = try await h.body("fs_list", ["vault": "Notes", "path": "/", "limit": 2, "cursor": first["next_cursor"]!])
        #expect(next.names == ["work"])
        #expect(next["more"] == false)
        let found = try await h.body("fs_list", ["vault": "Notes", "path": "/", "search": "TXT"])
        #expect(found.names.count == 5)
        let one = try await h.body("fs_list", ["vault": "Notes", "path": "/docs/a.txt"])
        #expect(one["kind"] == "file")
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

        // By uid, by name, or a vault that doesn't exist: the same answer, byte for byte but for the name asked for.
        let byName = try await h.call("fs_read", ["vault": "Finance", "path": "/q3.txt"])
        let none = try await h.call("fs_read", ["vault": "Nowhere", "path": "/q3.txt"])
        #expect(String(decoding: Harness.bytes(byName), as: UTF8.self).replacingOccurrences(of: "Finance", with: "Nowhere")
            == String(decoding: Harness.bytes(none), as: UTF8.self))
        #expect(none.refusalCode == "vault_not_found")
        let byUID = try await h.call("fs_read", ["vault": .string(finance.uid), "path": "/q3.txt"])
        h.source.lock.withLock { h.source.vaults.removeAll { $0.uid == finance.uid } }
        #expect(Harness.bytes(byUID) == Harness.bytes(try await h.call("fs_read", ["vault": .string(finance.uid), "path": "/q3.txt"])))
        // Writing there does nothing either.
        h.source.add(finance)
        #expect(try await h.call("fs_write", ["vault": .string(finance.uid), "path": "/x.txt", "data": "x"]).refusalCode == "vault_not_found")
        #expect(try finance.vault.list(finance.root).map(\.name) == ["q3.txt"])
    }

    @Test func anAppKeptOutOfAFolderSeesNothingOfIt() async throws {
        let (h, v) = try setUp(role: "manager")
        try keepOut(h, v)

        // List: the folder isn't there.
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/work"]).names == ["ok.txt"])
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/", "search": "secret"]).names.isEmpty)

        // Every call that names something inside it, as it answers now and once the folder really is gone: the same
        // bytes. List, read, write into, move in, move out, copy out, delete.
        let calls: [(String, JSONValue)] = [
            ("fs_list", ["vault": "Notes", "path": "/work/private"]),
            ("fs_list", ["vault": "Notes", "path": "/work/private/sub"]),
            ("fs_read", ["vault": "Notes", "path": "/work/private/secret.txt"]),
            ("fs_write", ["vault": "Notes", "path": "/work/private/new.txt", "data": "x"]),
            ("fs_mkdir", ["vault": "Notes", "path": "/work/private/new"]),
            ("fs_rename", ["vault": "Notes", "path": "/docs/a.txt", "to": "/work/private/a.txt"]),
            ("fs_rename", ["vault": "Notes", "path": "/work/private/secret.txt", "to": "/docs/s.txt"]),
            ("fs_copy", ["vault": "Notes", "path": "/work/private/secret.txt", "to": "/docs/s.txt"]),
            ("fs_copy", ["vault": "Notes", "path": "/docs/a.txt", "to": "/work/private/a.txt"]),
            ("fs_delete", ["vault": "Notes", "path": "/work/private", "recursive": true, "confirm": ["destructive": true]]),
        ]
        var hidden: [Data] = []
        for (tool, args) in calls { hidden.append(Harness.bytes(try await h.call(tool, args))) }

        // Recursive operations above it: refused, naming nothing inside.
        let above: [(String, JSONValue)] = [
            ("fs_delete", ["vault": "Notes", "path": "/work", "recursive": true, "confirm": ["destructive": true]]),
            ("fs_rename", ["vault": "Notes", "path": "/work", "to": "/docs/work"]),
            ("fs_rename", ["vault": "Notes", "path": "/work", "to": "/job"]),
            ("fs_copy", ["vault": "Notes", "path": "/work", "to": "/work-copy"]),
        ]
        for (tool, args) in above {
            let result = try await h.call(tool, args)
            #expect(result.refusalCode == "denied", "\(tool)")
            #expect(!result.text.contains("private") && !result.text.contains("secret") && !result.text.contains("**"))
        }
        #expect(try v.vault.list(v.root).count == 3)
        #expect(try v.vault.trash().isEmpty)

        // Now really gone: the same answers, byte for byte.
        let work = try #require(try v.vault.list(v.root).first { $0.name == "work" })
        let secretFolder = try #require(try v.vault.list(work.uid).first { $0.name == "private" })
        try v.vault.purge(secretFolder.uid)
        for (i, (tool, args)) in calls.enumerated() {
            #expect(hidden[i] == Harness.bytes(try await h.call(tool, args)), "\(tool) \(args)")
        }

        // What the app may do outside it works.
        _ = try await h.body("fs_write", ["vault": "Notes", "path": "/work/new.txt", "data": "fine"])
        _ = try await h.body("fs_rename", ["vault": "Notes", "path": "/work/ok.txt", "to": "/docs/ok.txt"])
    }

    // MARK: changes under the app

    @Test func grantsChangedBetweenListingAndActing() async throws {
        let (h, v) = try setUp(role: "manager")
        #expect(try await h.toolNames().contains("fs_write"))
        try h.grants.setRole(.basic("reader"), for: .codex, on: v.uid)
        #expect(try await h.call("fs_write", ["vault": "Notes", "path": "/later.txt", "data": "x"])["isError"] == true)
        try h.grants.setRole(nil, for: .codex, on: v.uid)
        #expect(try await h.call("fs_read", ["vault": "Notes", "path": "/readme.md"])["isError"] == true)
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

    @Test func aCopyThatFailsHalfwayLeavesNothingBehind() async throws {
        let (h, v) = try setUp(role: "manager")
        // The engine refuses the second file of the copy.
        let failing = FailingEngine(inner: v.access, failOn: 2)
        h.source.lock.withLock { h.source.engines[v.uid] = failing }
        let result = try await h.call("fs_copy", ["vault": "Notes", "path": "/docs", "to": "/docs-copy"])
        #expect(result["isError"] == true)
        #expect(try v.vault.list(v.root).map(\.name).sorted() == ["docs", "readme.md", "work"])
        // Its files are in the trash, not purged: someone may have put something in it meanwhile.
        let trashed = try v.vault.trash().map(\.name)
        #expect(trashed == ["a.txt"] || trashed == ["b.txt"])  // whichever was copied first
    }

    @Test func movingNeverMakesAnythingReadable() async throws {
        let (h, v) = try setUp(role: "manager")
        // The app sees /work/private and may move what is in it, but may not read it there.
        try h.grants.setOverrides([PathOverride(permission: "vault.fs.files.download", glob: "/work/private/**", effect: .deny)],
                                  for: .codex, on: v.uid)
        #expect(try await h.body("fs_list", ["vault": "Notes", "path": "/work/private"]).names.contains("secret.txt"))
        for (path, to) in [("/work/private/secret.txt", "/docs/s.txt"), ("/work/private", "/open"), ("/work", "/job")] {
            let result = try await h.call("fs_rename", ["vault": "Notes", "path": .string(path), "to": .string(to)])
            #expect(result.refusalCode == "denied", "\(path)")
            #expect(!result.text.contains("secret") || path.contains("secret"))
        }
        // Where the rule still covers it, and where nothing was closed, moving works.
        _ = try await h.body("fs_rename", ["vault": "Notes", "path": "/work/private/secret.txt", "to": "/work/private/s.txt"])
        _ = try await h.body("fs_rename", ["vault": "Notes", "path": "/docs", "to": "/papers"])
    }

    @Test func aFolderThatGainedSomethingMeanwhileIsLeftAlone() async throws {
        let (h, v) = try setUp(role: "manager")
        let racing = RacingEngine(inner: v.access) { try? v.add(["docs/new.txt": "just added"]) }
        h.source.lock.withLock { h.source.engines[v.uid] = racing }
        let result = try await h.call("fs_delete", ["vault": "Notes", "path": "/docs", "recursive": true,
                                                    "confirm": ["destructive": true]])
        #expect(result.refusalCode == "changed")
        #expect(try v.vault.trash().isEmpty)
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
        #expect(try await h.call("fs_read", ["vault": "Links", "path": "/out"]).refusalCode == "is_link")
        #expect(try await h.call("fs_list", ["vault": "Links", "path": "/", "cursor": "x"]).refusalCode == "bad_cursor")
        #expect(try await h.call("fs_list", ["vault": "Links", "path": "/out/passwd"]).refusalCode == "not_folder")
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
        let big = Data(count: (1 << 20) + 1).base64EncodedString()
        let tooBig = try await h.call("fs_write", ["vault": "Notes", "path": "/big.bin", "data": .string(big), "encoding": "base64"])
        #expect(tooBig["isError"] == true)
        try await withThrowingTaskGroup(of: JSONValue.self) { group in
            for _ in 0 ..< 6 {
                group.addTask { try await h.call("fs_read", ["vault": "Notes", "path": "/docs/a.txt"]) }
            }
            for try await result in group { #expect(result["isError"] == false) }
        }
    }
}

/// Refuses the `failOn`-th change it is asked to make; passes everything else on.
final class FailingEngine: VaultEngineAccess, @unchecked Sendable {
    let inner: any VaultEngineAccess
    let failOn: Int
    private let count = Mutex(0)

    init(inner: any VaultEngineAccess, failOn: Int) {
        self.inner = inner
        self.failOn = failOn
    }

    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        if case .copyFile = request, count.withLock({ $0 += 1; return $0 }) == failOn {
            throw .engine(status: VaultStatus.storeFailed, name: "store_failed")
        }
        return try await inner.perform(request)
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
            .trash(uid: "nope", expect: [EnginePlace(uid: "nope", path: "/x")], since: nil))
        #expect(stale == .failure(.changed))
        #expect(VaultEngineService.decode(Data("junk".utf8)) == .failure(.unavailable("Finder's side of this vault answered something Vaulthalla can't read.")))
    }
}

extension VaultEngineAccess {
    func result(_ request: EngineRequest) async -> Result<EngineAnswer, EngineOpFailure> {
        do throws(EngineOpFailure) { return .success(try await perform(request)) } catch { return .failure(error) }
    }
}
