import Foundation
import Testing
import VHContract
import VHCore
@testable import VHMCP

/// "Pause AI apps while Vaulthalla is locked": while `app-lock.json` beside the registry says AI apps are paused,
/// every tool (nodes_list included) is refused with one plain sentence and no node is contacted. A missing,
/// unreadable or newer file is "not paused", so a bridge that can't read the state behaves as before.
@Suite struct AppLockPauseTests {
    let registry = TempRegistry()
    let alpha = FakeDaemon(name: "alpha", tools: Catalog.standard)
    var lockURL: URL { AppLockShare.fileURL(besideRegistry: registry.store.fileURL) }

    private func client(_ agent: AgentClient? = .claudeCode) throws -> Client {
        try registry.writer.add(TempRegistry.paired("node-a", name: "Alpha"))
        var settings = Client.settings()
        settings.client = agent
        settings.accessURL = AgentAccess.fileURL(besideRegistry: registry.store.fileURL)
        settings.lockURL = lockURL
        return Client(registry: registry.store,
                      connector: FakeConnector(daemons: [NodeID(rawValue: "node-a"): alpha]),
                      settings: settings)
    }

    private func setPaused(_ paused: Bool) throws {
        try AppLockShare(agentsPaused: paused).save(to: lockURL)
    }

    /// Worth: a tool (nodes_list included) reaching a node while the app is locked, or the lock read only once.
    @Test func everyToolIsRefusedWhileTheAppIsLocked() async throws {
        defer { registry.remove() }
        let client = try client()
        try await client.initialize()
        try setPaused(true)

        for (tool, arguments) in [("nodes_list", [:]), ("vh_read", ["node": "Alpha", "command": "vault list"]),
                                  ("no_such_tool", ["node": "Alpha"])] as [(String, JSONValue)] {
            let refused = try await client.call(tool, arguments)
            #expect(refused["result"]?["isError"] == true)
            #expect(refused["result"]?.text == "Vaulthalla Desktop is locked. Unlock it to let AI apps work.")
        }
        #expect(alpha.calls.isEmpty, "no node is contacted while the app is locked")

        try setPaused(false)
        let allowed = try await client.call("vh_read", ["node": "Alpha", "command": "vault list"])
        #expect(allowed["result"]?.text == "alpha ran vh_read")

        try setPaused(true)
        let again = try await client.call("vh_read", ["node": "Alpha", "command": "vault list"])
        #expect(again["result"]?.text.contains("is locked") == true, "read on every call, not once")
    }

    /// Worth: a bridge without --client ignoring the app lock.
    @Test func aBridgeRegisteredByHandPausesToo() async throws {
        defer { registry.remove() }
        let client = try client(nil)
        try setPaused(true)
        let refused = try await client.call("vh_read", ["node": "Alpha", "command": "vault list"])
        #expect(refused["result"]?.text.contains("is locked") == true)
    }

    /// Worth: a missing, corrupt or newer app-lock.json blocking every tool.
    @Test func aStateItCannotReadBehavesAsBefore() async throws {
        defer { registry.remove() }
        let client = try client()
        // No file at all (the switch was never used).
        #expect(try await client.call("vh_read", ["node": "Alpha", "command": "vault list"])["result"]?.text
            == "alpha ran vh_read")
        for contents in ["{not json", #"{"version": 2, "agentsPaused": true, "since": "2026-12-02T10:00:00Z"}"#,
                         #"{"version": 1}"#] {
            try Data(contents.utf8).write(to: lockURL)
            let call = try await client.call("vh_read", ["node": "Alpha", "command": "vault list"])
            #expect(call["result"]?.text == "alpha ran vh_read", "\(contents)")
        }
        try AppLockShare.remove(at: lockURL)
        try AppLockShare.remove(at: lockURL)  // already gone: fine
    }

    /// Worth: app-lock.json leaking more than the paused flag and its time to other processes.
    @Test func theSharedStateHoldsABooleanAndATimestampOnly() throws {
        defer { registry.remove() }
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AppLockShare(agentsPaused: true, since: Date(timeIntervalSince1970: 1_796_000_000)).save(to: lockURL)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: lockURL)) as? [String: Any]
        #expect(Set(object?.keys ?? [:].keys) == ["version", "agentsPaused", "since"])
        #expect(AppLockShare.agentsPaused(at: lockURL))
    }
}
