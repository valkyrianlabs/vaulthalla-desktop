import Darwin
import Foundation
import Synchronization
import Testing
import VHAgentWire
import VHCore
import VHRecovery
import VHVaultKeys
@testable import VHVaultAccess
@testable import VHVaultAgents
@testable import VHVaultEngine

/// A value shared across tasks (Mutex can't be captured by closures that outlive a borrow).
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

struct AcceptAll: PeerCheck {
    func refusal(_ peer: AgentPeer) -> String? { nil }
}

/// One vault on the in-memory bucket, created with key 1, its state in a temporary folder.
final class TestVault: @unchecked Sendable {
    let uid: String
    let name: String
    let vault: Vault
    let directory: URL
    let changes = Locked(0)

    init(name: String) throws {
        let wire = Uid.random()
        uid = wire.base32
        self.name = name
        directory = FileManager.default.temporaryDirectory.appending(path: "vhagents-\(UUID().uuidString)")
        let key = newVaultKey()
        let keys = MemoryVaultKeys([1: key], current: 1)
        let (vault, _) = try Vault.open(uid: wire, store: MemoryBucket(), keys: keys, stateURL: directory.appending(path: "state"),
                                        nodeID: "mac-a", createName: name, stateWrites: .unflushed)
        let envelope = try KEV1.wrap(vaultKey: key, suite: .x25519, keyVersion: 1, vaultUid: wire,
                                     recipientPublicKey: RecoverySeed.generate().x25519PublicKey())
        try vault.addKey(version: 1, key: key, envelopes: [envelope])
        self.vault = vault
    }

    var root: String { try! vault.rootUID() }

    /// Makes folders and files: a path ending in "/" is a folder.
    func add(_ paths: [String: String]) throws {
        for path in paths.keys.sorted() {
            var parent = root
            let parts = path.split(separator: "/").map(String.init)
            for (i, part) in parts.enumerated() {
                let last = i == parts.count - 1
                if let existing = try vault.list(parent).first(where: { $0.name == part && !$0.trashed }) {
                    parent = existing.uid
                    continue
                }
                if last && !path.hasSuffix("/") {
                    try vault.write(Data(paths[path]!.utf8), parent: parent, name: part)
                } else {
                    parent = try vault.mkdir(parent: parent, name: part).uid
                }
            }
        }
    }

    var access: LocalEngineAccess {
        LocalEngineAccess(vault: vault) { [changes] _ in changes.withLock { $0 += 1 } }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// The app's vaults as the tools see them: held vaults and their engines, or an engine of the test's own.
final class TestSource: AgentVaultSource, @unchecked Sendable {
    let lock = NSLock()
    var vaults: [HeldVault] = []
    var engines: [String: any VaultEngineAccess] = [:]
    /// Kept alive with the source: a vault's folder goes when its TestVault does.
    var kept: [TestVault] = []
    /// The vaults whose engine was asked for, in order.
    var asked: [String] = []

    func add(_ v: TestVault, inFinder: Bool = false) {
        lock.withLock {
            kept.append(v)
            vaults.append(HeldVault(uid: v.uid, name: v.name, inFinder: inFinder))
            engines[v.uid] = v.access
        }
    }

    func heldVaults() async -> [HeldVault] { lock.withLock { vaults } }

    func engine(for uid: String) async -> AgentVaultEngine {
        lock.withLock {
            asked.append(uid)
            return engines[uid].map { .ready($0) } ?? .unavailable("This vault isn't open yet.")
        }
    }
}

/// Everything a test needs: grants in memory, the tools, and the app's real socket server in a temporary folder that
/// every call goes through (the bridge's side of the wire, with an injected peer check).
final class Harness: @unchecked Sendable {
    let grants = AIAppGrants(store: AccessStore(items: MemoryAccountItemStore()))
    let source = TestSource()
    let paused = Locked(false)
    let tools: ThisMacTools
    let server: AgentServer
    let client: AppSocketClient
    let location: AgentSocketLocation

    init() throws {
        let paused = paused
        tools = ThisMacTools(grants: grants, source: source, isPaused: { paused.withLock { $0 } })
        let base = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "vha-\(UUID().uuidString.prefix(8))")
        location = AgentSocketLocation(directory: base.appending(path: "ai", directoryHint: .isDirectory))
        let tools = tools
        server = AgentServer(location: location, peerCheck: AcceptAll()) { await tools.handle($0) }
        try server.start()
        client = AppSocketClient(location: location, peerCheck: AcceptAll(), timeout: .seconds(30))
    }

    deinit {
        server.stop()
        try? FileManager.default.removeItem(at: location.directory.deletingLastPathComponent())
    }

    func answer(_ request: AgentRequest) async throws -> AgentAnswer { try await client.send(request) }

    func toolNames(_ app: AgentClient = .codex) async throws -> [String] {
        try await answer(AgentRequest(client: app, method: .list)).tools?.compactMap { $0["name"]?.stringValue } ?? []
    }

    func call(_ name: String, _ arguments: JSONValue, as app: AgentClient = .codex) async throws -> JSONValue {
        try #require(try await answer(AgentRequest(client: app, method: .call, name: name, arguments: arguments)).result)
    }

    /// A successful result's JSON body (structuredContent; vaults_accessible_list's text, as a node's).
    func body(_ name: String, _ arguments: JSONValue, as app: AgentClient = .codex) async throws -> JSONValue {
        let result = try await call(name, arguments, as: app)
        #expect(result["isError"] == false, "\(name): \(result.text)")
        if let structured = result["structuredContent"] { return structured }
        return try JSONDecoder().decode(JSONValue.self, from: Data(result.text.utf8))
    }

    /// The bytes of a result as it goes on the wire.
    static func bytes(_ value: JSONValue) -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try! e.encode(value)
    }
}

extension JSONValue {
    var text: String { self["content"]?.arrayValue?.first?["text"]?.stringValue ?? "" }
    /// vl-mcp's refusal code (`_meta["vaulthalla/fs_refused"].code`).
    var refusalCode: String? { self["_meta"]?["vaulthalla/fs_refused"]?["code"]?.stringValue }
    var names: [String] { self["entries"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? [] }
}
