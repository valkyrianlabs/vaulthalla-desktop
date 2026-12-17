import Foundation
import Synchronization
import Testing
import VHAgentWire
import VHContract
import VHCore
@testable import VHMCP

/// The app as the bridge reaches it: answers set by the test, requests recorded.
final class FakeLink: ThisMacLink, @unchecked Sendable {
    struct State {
        var enabled = true
        var running = true
        var hint: Set<String> = []
        var tools: [JSONValue] = []
        var refused: (String, AgentWire.Refusal)?
        var requests: [AgentRequest] = []
    }

    let state = Mutex(State())
    let (stream, continuation) = AsyncStream<Void>.makeStream()

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    var requests: [AgentRequest] { state.withLock { $0.requests } }

    func isEnabled() -> Bool { state.withLock { $0.enabled } }
    func clientsWithAccess() -> Set<String> { state.withLock { $0.hint } }
    func changes() -> AsyncStream<Void> { stream }

    func send(_ request: AgentRequest) async throws(AgentWireError) -> AgentAnswer {
        let s = state.withLock { s in
            s.requests.append(request)
            return s
        }
        guard s.running else { throw .appNotRunning }
        if let (words, reason) = s.refused { return AgentAnswer(refused: words, reason: reason) }
        switch request.method {
        case .list: return AgentAnswer(tools: s.tools)
        case .call:
            return AgentAnswer(result: ["content": [["type": "text", "text": .string("this mac ran \(request.name ?? "")")]],
                                        "isError": false])
        }
    }
}

/// Worth: catches This Mac not behaving as one more node to an AI app (listed in nodes_list, named by id or "This
/// Mac", its vaults_accessible_list merged with the nodes'), being listed when the feature is off or the app has no
/// access, the bridge doing anything but carry (vh commands, a closed app, the lock), or a node named "This Mac"
/// becoming unreachable.
@Suite struct ThisMacBridgeTests {
    let registry = TempRegistry()
    let link = FakeLink()

    static let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "VHVaultAgentsTests/Fixtures/vaults_accessible_list.json")

    static func nodeVaultsList() throws -> JSONValue {
        try #require(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixture))["tool"])
    }

    static let fsList: JSONValue = [
        "name": "fs_list", "title": "List a directory.", "description": "List a directory.\nEffect: read.",
        "inputSchema": ["type": "object", "properties": ["vault": ["type": "string"], "path": ["type": "string"]],
                        "required": ["vault", "path"], "additionalProperties": false],
        "annotations": Catalog.annotations("read", title: "List a directory."),
    ]

    func client(nodeName: String = "Alpha", agent: AgentClient? = .codex,
                daemon: FakeDaemon = FakeDaemon(name: "alpha", tools: Catalog.standard)) throws -> Client {
        try registry.writer.add(TempRegistry.paired("node-a", name: nodeName))
        var settings = Client.settings()
        settings.client = agent
        settings.lockURL = AppLockShare.fileURL(besideRegistry: registry.store.fileURL)
        settings.thisMac = link
        return Client(registry: registry.store, connector: FakeConnector(daemons: [NodeID(rawValue: "node-a"): daemon]),
                      settings: settings)
    }

    @Test func thisMacIsANodeWhereTheAppHasAccess() async throws {
        defer { registry.remove() }
        let vaultsList = try Self.nodeVaultsList()
        link.set { $0.tools = [vaultsList, Self.fsList] }
        let daemon = FakeDaemon(name: "alpha", tools: Catalog.standard + [vaultsList])
        let client = try client(daemon: daemon)
        try await client.initialize()

        let rows = try await client.nodeRows()
        let mac = try #require(rows.first { $0["id"] == "this-mac" })
        #expect(mac == ["id": "this-mac", "name": "This Mac", "kind": "this_mac", "reachable": true])

        let tools = try await client.tools()
        // One vaults_accessible_list for the node and This Mac: the same definition, merged.
        #expect(JSONValue.array(tools).toolNames.filter { $0.hasPrefix("vaults_accessible_list") } == ["vaults_accessible_list"])
        let merged = try #require(tools.first { $0["name"] == "vaults_accessible_list" })
        #expect(merged["inputSchema"]?["properties"]?["node"]?["description"]?.stringValue?
            .hasSuffix("Offered by: Alpha (node-a), This Mac (this-mac).") == true)
        #expect(JSONValue.array(tools).toolNames.contains("fs_list"))

        // By id and by name; the node argument never reaches the app.
        let byID = try await client.call("fs_list", ["node": "this-mac", "vault": "Notes", "path": "/"])
        #expect(byID["result"]?.text == "this mac ran fs_list")
        let byName = try await client.call("vaults_accessible_list", ["node": "this mac"])
        #expect(byName["result"]?.text == "this mac ran vaults_accessible_list")
        #expect(link.requests.last?.arguments == [:])
        #expect(link.requests.last?.agent == .codex)
        let onNode = try await client.call("vaults_accessible_list", ["node": "Alpha"])
        #expect(onNode["result"]?.text == "alpha ran vaults_accessible_list")
    }

    @Test func vhCommandsAreNotOfferedOnThisMac() async throws {
        defer { registry.remove() }
        link.set { $0.tools = [Self.fsList] }
        let client = try client()
        _ = try await client.tools()
        for tool in ["vh_read", "vh_run"] {
            let result = try await client.call(tool, ["node": "this-mac", "command": "vault list"])
            #expect(result["result"]?["isError"] == true)
            #expect(result["result"]?.text.contains("has no vh command line") == true)
            #expect(result["result"]?.text.contains("fs_list") == true)
        }
        #expect(!link.requests.contains { $0.method == .call })
    }

    @Test func notListedWithoutAccessTheFeatureOrAClient() async throws {
        defer { registry.remove() }
        // No grant for this app: the app lists nothing.
        let client = try client()
        #expect(try await client.nodeRows().allSatisfy { $0["id"] != "this-mac" })
        let none = try await client.call("fs_list", ["node": "this-mac", "vault": "x", "path": "/"])
        #expect(none["error"] != nil || none["result"]?["isError"] == true)
        #expect(!link.requests.contains { $0.method == .call })

        // The feature switched off: the app isn't even asked.
        link.set {
            $0.tools = [Self.fsList]
            $0.enabled = false
            $0.requests = []
        }
        #expect(try await client.nodeRows().allSatisfy { $0["id"] != "this-mac" })
        #expect(try await client.tools().names.allSatisfy { !$0.hasPrefix("fs_") })
        #expect(link.requests.isEmpty)
    }

    @Test func aBridgeWithoutAClientNeverOffersThisMac() async throws {
        defer { registry.remove() }
        link.set { $0.tools = [Self.fsList] }
        let client = try client(agent: nil)
        #expect(try await client.nodeRows().allSatisfy { $0["id"] != "this-mac" })
        #expect(link.requests.isEmpty)
    }

    @Test func theAppClosedSaysVaulthallaMustBeOpenAndNeverLaunchesIt() async throws {
        defer { registry.remove() }
        link.set {
            $0.running = false
            $0.hint = ["codex"]
        }
        let client = try client()
        let mac = try #require(try await client.nodeRows().first { $0["id"] == "this-mac" })
        #expect(mac["reachable"] == false)
        #expect(mac["problem"]?.stringValue == ThisMac.closedText)
        let call = try await client.call("fs_list", ["node": "This Mac", "vault": "Notes", "path": "/"])
        #expect(call["result"]?.text == ThisMac.closedText)
        #expect(call["result"]?["isError"] == true)

        // Another app's hint doesn't list it for this one.
        link.set { $0.hint = ["claude-code"] }
        #expect(try await client.nodeRows().allSatisfy { $0["id"] != "this-mac" })
    }

    @Test func theLockAndTheAppsRefusalAreSaid() async throws {
        defer { registry.remove() }
        link.set { $0.tools = [Self.fsList] }
        let client = try client()
        _ = try await client.tools()
        try AppLockShare(agentsPaused: true).save(to: AppLockShare.fileURL(besideRegistry: registry.store.fileURL))
        let locked = try await client.call("fs_list", ["node": "this-mac", "vault": "Notes", "path": "/"])
        #expect(locked["result"]?.text == "Vaulthalla Desktop is locked. Unlock it to let AI apps work.")
        #expect(!link.requests.contains { $0.method == .call })

        try AppLockShare(agentsPaused: false).save(to: AppLockShare.fileURL(besideRegistry: registry.store.fileURL))
        // The app paused on its own side (its lock moved first): the same words.
        link.set { $0.refused = (ThisMac.closedText, .paused) }
        let paused = try await client.call("fs_list", ["node": "this-mac", "vault": "Notes", "path": "/"])
        #expect(paused["result"]?.text == "Vaulthalla Desktop is locked. Unlock it to let AI apps work.")
    }

    @Test func aNodeNamedThisMacStaysReachableById() async throws {
        defer { registry.remove() }
        link.set { $0.tools = [Self.fsList] }
        let client = try client(nodeName: "This Mac")
        _ = try await client.tools()
        let ambiguous = try await client.call("vh_read", ["node": "This Mac", "command": "vault list"])
        #expect(ambiguous["result"]?.text.contains("Several nodes are named This Mac") == true)
        let node = try await client.call("vh_read", ["node": "node-a", "command": "vault list"])
        #expect(node["result"]?.text == "alpha ran vh_read")
        let mac = try await client.call("fs_list", ["node": "this-mac", "vault": "Notes", "path": "/"])
        #expect(mac["result"]?.text == "this mac ran fs_list")
    }

    @Test func theAppsWordThatToolsChangedIsPassedOn() async throws {
        defer { registry.remove() }
        let client = try client()
        try await client.initialize()
        #expect(!(try await client.tools()).names.contains("fs_list"))
        link.set { $0.tools = [Self.fsList] }
        link.continuation.yield()
        try await client.wait("list_changed", for: Client.isListChanged)
        #expect(try await client.tools().names.contains("fs_list"))
    }
}

extension Array where Element == JSONValue {
    var names: [String] { compactMap { $0["name"]?.stringValue } }
}
