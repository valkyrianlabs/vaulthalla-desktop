import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
import VHIdentity
@testable import VHMCP
@testable import VHNodes
import VHTransport

/// The bridge as a credential consumer, through the production ``CredentialConnector`` bookkeeping and the real
/// `CredentialReader` choice of record and key, with the Keychain and the network replaced by ``OwnerKeychain`` and
/// ``FakeDaemon``: which key each node and each AI app gets, a server with another key, a missing key, the owner's
/// rotation (reload and retry once on a refusal) and a revocation. `IntegrationTLSTests` keeps the one check that needs
/// the real TLS stack and Keychain.
@Suite struct CredentialTests {
    let registry = TempRegistry()
    let alpha = FakeDaemon(name: "alpha", tools: Catalog.standard)
    let beta = FakeDaemon(name: "beta", tools: Catalog.standard)
    let keychain = OwnerKeychain()
    static let pin = Data(repeating: 7, count: 32)

    private func source(client: AgentClient? = nil,
                        access: @escaping @Sendable () throws -> AgentAccess = { AgentAccess() }) -> FakeKeychainSource {
        FakeKeychainSource(registry: registry.store, keychain: keychain,
                           daemons: [NodeID(rawValue: "node-a"): alpha, NodeID(rawValue: "node-b"): beta],
                           client: client, access: access)
    }

    // MARK: - The bridge

    /// Worth: a node whose server key doesn't match the pin offering tools, being sent anything, or misexplained.
    @Test func aServerWithAnotherKeyIsReportedAndSentNothing() async throws {
        defer { registry.remove() }
        try registry.writer.add(TempRegistry.paired("node-a", name: "Alpha"))
        alpha.set { $0.wrongServerKey = true }
        let client = Client(registry: registry.store, connector: FakeConnector(daemons: [NodeID(rawValue: "node-a"): alpha]))

        #expect(JSONValue.array(try await client.tools()).toolNames == ["nodes_list"])
        let row = try #require(try await client.nodeRows().first)
        #expect(row["reachable"] == false)
        #expect(row["problem"]?.stringValue?.contains("doesn't match") == true)
        #expect(alpha.methods.isEmpty, "nothing was sent to a server with the wrong key")
    }

    /// Worth: a node whose device key is gone from the Keychain reported without saying so, or contacted anyway.
    @Test func aMissingDeviceKeyIsExplained() async throws {
        defer { registry.remove() }
        try registry.writer.add(TempRegistry.paired("node-a", name: "Alpha"))
        let client = Client(registry: registry.store, connector: CredentialConnector(source: source()))

        let row = try #require(try await client.nodeRows().first)
        #expect(row["reachable"] == false)
        #expect(row["problem"]?.stringValue?.contains("key for the node is missing") == true)
        #expect(alpha.methods.isEmpty)
    }

    /// The bridge is a credential consumer: when the owner (the app) rotates this Mac's key, the node refuses the old
    /// one, and the bridge reloads the Keychain and the registry and retries once with the owner's new key. When the
    /// node revokes the key, the reload changes nothing and the refusal stands: the node is reported revoked.
    /// Worth: a call failing after the owner's rotation, retrying more than once, or a revocation not reported as one.
    @Test func survivesTheOwnersRotationAndReportsARevocation() async throws {
        defer { registry.remove() }
        var node = TempRegistry.paired("node-a", name: "Alpha", pin: Self.pin, deviceID: "mac-1")
        try registry.writer.add(node)
        keychain.set("node-a", current: "mac-1")
        alpha.set { $0.acceptedKeys = ["mac-1"] }
        let source = source()
        let client = Client(registry: registry.store, connector: CredentialConnector(source: source))
        try await client.initialize()
        let before = try await client.call("vh_read", ["node": "Alpha", "command": "status"])
        #expect(before["result"]?.text == "alpha ran vh_read")

        // The owner rotates: the new key replaces the old one, the node accepts only the new one, and the owner records
        // the new device id.
        keychain.set("node-a", current: "mac-2")
        alpha.set { $0.acceptedKeys = ["mac-2"] }
        node.pairing = .paired(serverSPKISHA256: Self.pin, deviceID: "mac-2", since: .now)
        try registry.writer.update(node)

        let after = try await client.call("vh_read", ["node": "Alpha", "command": "status"])
        #expect(after["result"]?.text == "alpha ran vh_read", "the call survives the rotation")
        #expect(alpha.presentedKeys.first == "mac-1")
        #expect(alpha.presentedKeys.last == "mac-2")
        #expect(source.events.reloads == [.init(node: node.id, refusing: "mac-1")], "one reload, naming the refused key")
        #expect(alpha.calls.count == 2, "the refused request never ran")

        // Revoked: refused, reloaded (nothing newer), refused again.
        alpha.set { $0.acceptedKeys = [] }
        let refused = try await client.call("vh_read", ["node": "Alpha", "command": "status"])
        #expect(refused["result"]?["isError"] == true)
        #expect(refused["result"]?.text.contains("isn't paired with the node any more") == true)
        #expect(source.events.reloads.dropFirst().first == .init(node: node.id, refusing: "mac-2"))
        let row = try #require(try await client.nodeRows().first)
        #expect(row["reachable"] == false)
        #expect(row["problem"]?.stringValue?.contains("revoked this Mac") == true)
        #expect(JSONValue.array(try await client.tools()).toolNames == ["nodes_list"])
        #expect(alpha.calls.count == 2)

        // The bridge changed nothing: the record is as the owner left it.
        let saved = try registry.store.reload().map(\.pairing)
        guard case .paired(_, let savedID, _)? = saved.first, saved.count == 1 else {
            Issue.record("the record changed: \(saved)")
            return
        }
        #expect(savedID == "mac-2")
        await client.bridge.shutdown()
    }

    /// An AI app's own pairing: the bridge for that client presents the app's own key, never this Mac's; another
    /// client with own pairing chosen and none made gets nothing; and when the node refuses the app's key, the node is
    /// unavailable instead of falling back to this Mac's key.
    /// Worth: an AI app's bridge presenting this Mac's key, by default or after its own key was refused.
    @Test func eachClientPresentsItsOwnIdentityAndNeverFallsBack() async throws {
        defer { registry.remove() }
        var node = TempRegistry.paired("node-a", name: "Alpha", pin: Self.pin, deviceID: "mac-1")
        node.agentIdentities["codex"] = AgentIdentity(deviceID: "codex-1", deviceName: "Codex on Test Mac",
                                                      certificate: Data(), serverSPKISHA256: Self.pin, pairedAt: .now)
        try registry.writer.add(node)
        keychain.set("node-a", current: "mac-1")
        keychain.set(AgentIdentity.keyTag(node: node.id, client: .codex), current: "codex-1")
        alpha.set { $0.acceptedKeys = ["codex-1"] }
        let accessURL = AgentAccess.fileURL(besideRegistry: registry.store.fileURL)
        var access = AgentAccess()
        access.setOwnPairing(true, for: .claudeCode)
        try access.save(to: accessURL)

        func bridge(_ client: AgentClient) -> Client {
            var settings = Client.settings()
            settings.client = client
            settings.accessURL = accessURL
            let source = source(client: client, access: { try AgentAccess.load(from: accessURL) })
            return Client(registry: registry.store, connector: CredentialConnector(source: source), settings: settings)
        }

        let forCodex = bridge(.codex)
        let ran = try await forCodex.call("vh_read", ["node": "Alpha", "command": "vault list"])
        #expect(ran["result"]?.text == "alpha ran vh_read")
        #expect(!alpha.presentedKeys.isEmpty && alpha.presentedKeys.allSatisfy { $0 == "codex-1" },
                "Codex's own key, never this Mac's")
        let codexRow = try #require(try await forCodex.nodeRows().first)
        #expect(codexRow["identity"] == "own" && codexRow["reachable"] == true)
        await forCodex.bridge.shutdown()

        // Claude Code: own pairing chosen, none made: listed as unavailable with the reason, never contacted.
        let seen = alpha.presentedKeys.count
        let forClaude = bridge(.claudeCode)
        let claudeRow = try #require(try await forClaude.nodeRows().first)
        #expect(claudeRow["available"] == false)
        #expect(claudeRow["problem"]?.stringValue?.contains("no pairing of its own") == true)
        let refusedCall = try await forClaude.call("vh_read", ["node": "Alpha", "command": "vault list"])
        #expect(refusedCall["result"]?.text.contains("no pairing of its own") == true)
        #expect(alpha.presentedKeys.count == seen)
        await forClaude.bridge.shutdown()

        // The node revokes Codex's device (it accepts only this Mac's key now): Codex's calls fail, and this Mac's key
        // is never offered instead.
        alpha.set { $0.acceptedKeys = ["mac-1"] }
        let afterRevoke = bridge(.codex)
        let failed = try await afterRevoke.call("vh_read", ["node": "Alpha", "command": "vault list"])
        #expect(failed["error"] != nil || failed["result"]?["isError"] == true, "\(failed)")
        #expect(alpha.presentedKeys.count > seen, "Codex's key was offered again")
        #expect(!alpha.presentedKeys.contains("mac-1"), "no fallback to this Mac's pairing")
        await afterRevoke.bridge.shutdown()
    }

    // MARK: - The connector's bookkeeping

    /// Worth: a reload after a refusal not told which key was refused, so a rotation in flight retries the refused key.
    @Test func aReloadNamesTheKeyLastPresentedToThatNode() async throws {
        defer { registry.remove() }
        let a = TempRegistry.paired("node-a", name: "Alpha")
        let b = TempRegistry.paired("node-b", name: "Beta")
        try registry.writer.add(a)
        try registry.writer.add(b)
        keychain.set("node-a", current: "a-1")
        keychain.set("node-b", current: "b-1")
        let source = source()
        let connector = CredentialConnector(source: source)
        _ = try await connector.connect(a, idleTimeout: .seconds(1))
        _ = try await connector.connect(b, idleTimeout: .seconds(1))

        // A rotation in flight on Alpha, and a server pin the owner promoted meanwhile.
        keychain.set("node-a", current: "a-1", pending: "a-2")
        var promoted = a
        promoted.nextServerSPKISHA256 = Data(repeating: 8, count: 32)
        try registry.writer.update(promoted)

        let first = try await connector.reconnect(afterRefusalOf: a, idleTimeout: .seconds(1))
        #expect(first.node.nextServerSPKISHA256 == promoted.nextServerSPKISHA256,
                "the reconnect carries the owner's newer record")
        _ = try await connector.reconnect(afterRefusalOf: a, idleTimeout: .seconds(1))
        _ = try await connector.reconnect(afterRefusalOf: b, idleTimeout: .seconds(1))
        #expect(source.events.reloads == [.init(node: a.id, refusing: "a-1"), .init(node: a.id, refusing: "a-2"),
                                          .init(node: b.id, refusing: "b-1")])
        #expect(source.events.transports.map(\.key) == ["a-1", "b-1", "a-2", "a-1", "b-1"])
    }

    /// Worth: a node whose last transport failed reconnecting over the stale route instead of selecting it again.
    @Test func connectingAgainSelectsTheRouteAgain() async throws {
        defer { registry.remove() }
        let a = TempRegistry.paired("node-a", name: "Alpha")
        let b = TempRegistry.paired("node-b", name: "Beta")
        try registry.writer.add(a)
        try registry.writer.add(b)
        keychain.set("node-a", current: "a-1")
        keychain.set("node-b", current: "b-1")
        let source = source()
        let connector = CredentialConnector(source: source)
        _ = try await connector.connect(a, idleTimeout: .seconds(1))
        _ = try await connector.connect(a, idleTimeout: .seconds(1))
        _ = try await connector.reconnect(afterRefusalOf: a, idleTimeout: .seconds(1))
        _ = try await connector.connect(b, idleTimeout: .seconds(1))
        #expect(source.events.transports.map(\.reselectingRoute) == [false, true, false, false])
    }

    /// Worth: a credential failure shown to the AI app as the wrong reason (revoked as missing, an app's reason lost).
    @Test func credentialFailuresReadAsTheBridgesFailures() async throws {
        defer { registry.remove() }
        let mapped: [(CredentialFailure, NodeConnectFailure)] = [
            (.unknownNode(NodeID(rawValue: "x")), .notPaired), (.notPaired, .notPaired), (.revoked, .revoked),
            (.missingKey, .missingKey), (.keychain("denied"), .keychain("denied")), (.registry("bad"), .registry("bad")),
            (.unavailable("Turned off."), .unavailable("Turned off.")),
        ]
        for (failure, expected) in mapped { #expect(NodeConnectFailure(failure) == expected, "\(failure)") }
        #expect(NodeConnectFailure.revoked.message.contains("revoked this Mac"))
        #expect(NodeConnectFailure.missingKey.message.contains("key for the node is missing"))
        #expect(NodeConnectFailure.unavailable("Turned off.").message == "Turned off.")

        // Through the connector: the record or the Keychain decides before any transport is made.
        let connector = CredentialConnector(source: source())
        var revoked = TempRegistry.paired("node-a", name: "Alpha")
        revoked.pairing = .revoked(at: .now)
        var unpaired = TempRegistry.paired("node-b", name: "Beta")
        unpaired.pairing = .unpaired
        let keyless = TempRegistry.paired("node-b", name: "Beta")
        for (node, expected) in [(revoked, NodeConnectFailure.revoked), (unpaired, .notPaired), (keyless, .missingKey)] {
            do {
                _ = try await connector.connect(node, idleTimeout: .seconds(1))
                Issue.record("\(node.pairing) connected")
            } catch {
                #expect(error == expected)
            }
        }
        #expect(connector.source.events.transports.isEmpty)
    }
}

// MARK: - Fakes

/// The owner's Keychain as a consumer sees it, by key tag: the current key and a rotation's pending replacement, as
/// device ids. The test plays the owner and changes it; the bridge only reads.
final class OwnerKeychain: Sendable {
    private let keys = Mutex<[String: (current: String?, pending: String?)]>([:])

    func set(_ tag: String, current: String?, pending: String? = nil) {
        keys.withLock { $0[tag] = (current, pending) }
    }

    func entry(_ tag: String) -> (current: String?, pending: String?) {
        keys.withLock { $0[tag] ?? (nil, nil) }
    }
}

struct FakeCredentials: PresentedCredentials {
    let node: Node
    let deviceID: String
}

/// A ``CredentialSource`` on in-memory keys. Which record and which key tag to present is the real
/// `CredentialReader`'s choice (`presented(_:)`, `record(_:)`); only the Keychain lookup is ``OwnerKeychain``,
/// following `CredentialReader.reload`'s rule (the newest key that isn't the refused one), and the transport reaches a
/// ``FakeDaemon``, presenting the key's id.
struct FakeKeychainSource: CredentialSource {
    struct Reload: Equatable, Sendable {
        var node: NodeID
        var refusing: String?
    }

    struct Made: Equatable, Sendable {
        var node: NodeID
        var key: String
        var reselectingRoute: Bool
    }

    final class Events: Sendable {
        private let state = Mutex<(reloads: [Reload], transports: [Made])>(([], []))
        var reloads: [Reload] { state.withLock { $0.reloads } }
        var transports: [Made] { state.withLock { $0.transports } }
        func record(_ reload: Reload) { state.withLock { $0.reloads.append(reload) } }
        func record(_ made: Made) { state.withLock { $0.transports.append(made) } }
    }

    /// Never asked for a key: the reader serves only its choice of record and tag.
    static let unusedKeys = DeviceKeys(
        primary: DeviceIdentityStore(configuration: .init(namespace: "sh.vaulthalla.app.test.never-read",
                                                          keychain: .fileBased)),
        development: nil)

    let reader: CredentialReader
    let keychain: OwnerKeychain
    let daemons: [NodeID: FakeDaemon]
    let events = Events()

    init(registry: NodeStore?, keychain: OwnerKeychain, daemons: [NodeID: FakeDaemon], client: AgentClient? = nil,
         access: @escaping @Sendable () throws -> AgentAccess = { AgentAccess() }) {
        self.reader = CredentialReader(registry: registry, keys: Self.unusedKeys, client: client, access: access)
        self.keychain = keychain
        self.daemons = daemons
    }

    func load(_ node: Node) async throws(CredentialFailure) -> FakeCredentials {
        let (presented, tag) = try reader.presented(node)
        guard let key = keychain.entry(tag).current else { throw .missingKey }
        return FakeCredentials(node: presented, deviceID: key)
    }

    func reload(_ node: Node, refusing refusedDeviceID: String?) async throws(CredentialFailure) -> FakeCredentials {
        events.record(Reload(node: node.id, refusing: refusedDeviceID))
        let (fresh, tag) = try reader.presented(try reader.record(node.id) ?? node)
        let (current, pending) = keychain.entry(tag)
        guard let chosen = [current, pending].compactMap(\.self).first(where: { $0 != refusedDeviceID }) ?? current
        else { throw .missingKey }
        return FakeCredentials(node: fresh, deviceID: chosen)
    }

    func transport(_ credentials: FakeCredentials, reselectingRoute: Bool, idleTimeout: Duration)
        async throws(NodeConnectFailure) -> any NodeMCPTransport
    {
        guard let daemon = daemons[credentials.node.id] else { throw .invalidAddress }
        events.record(Made(node: credentials.node.id, key: credentials.deviceID, reselectingRoute: reselectingRoute))
        return FakeTransport(daemon: daemon, presenting: credentials.deviceID)
    }
}
