import Foundation
import Testing
import VHCore
import VHIdentity
@testable import VHNodes

/// Backend choice: Secure Enclave first, a software key in the fallback store when the build lacks entitlements, and
/// never a silent change for a node that has a key. On in-memory stores (``MemoryIdentityStore``).
@Suite struct DeviceKeysTests {
    /// Worth: an unsigned or development build still pairs (software key in the fallback store) instead of failing on
    /// the Secure Enclave, and an existing key is reused wherever it lives, replaced only when pairing again.
    @Test func fallsBackToASoftwareKeyWithoutEntitlements() async throws {
        let fallback = MemoryIdentityStore()
        let registry = try TestRegistry()
        defer { registry.remove() }
        let keys = DeviceKeys(primary: MemoryIdentityStore(entitled: false), development: fallback,
                              lease: registry.lease)
        #expect(keys.preferredBackend == .secureEnclave)

        let created = try await keys.identityForPairing(nodeTag: "node-r", deviceName: "Test Mac",
                                                        replacingExisting: false)
        #expect(created.backend == .software)
        #expect(created.backend.displayName == "Software key (development build)")
        #expect(try await fallback.identity(for: "node-r")?.spkiSHA256 == created.spkiSHA256)

        // An existing key is found and reused wherever it lives; only pairing again replaces it.
        #expect(try await keys.identity(for: "node-r")?.spkiSHA256 == created.spkiSHA256)
        let reused = try await keys.identityForPairing(nodeTag: "node-r", deviceName: "Test Mac",
                                                       replacingExisting: false)
        #expect(reused.spkiSHA256 == created.spkiSHA256)
        let fresh = try await keys.identityForPairing(nodeTag: "node-r", deviceName: "Test Mac",
                                                      replacingExisting: true)
        #expect(fresh.spkiSHA256 != created.spkiSHA256)

        // Rotation stays in the store that holds the key.
        let rotation = try await keys.rotate(for: "node-r", serverSPKISHA256: Data(repeating: 7, count: 32))
        #expect(try await fallback.pendingRotation(for: "node-r")?.spkiSHA256 == rotation.replacement.spkiSHA256)
        try await keys.completeRotation(for: "node-r")
        #expect(try await keys.identity(for: "node-r")?.spkiSHA256 == rotation.replacement.spkiSHA256)

        try await keys.deleteIdentity(for: "node-r")
        #expect(try await keys.identity(for: "node-r") == nil)
        #expect(try await keys.pendingRotation(for: "node-r") == nil)
    }

    /// Worth: a session whose key vanished says so and asks for pairing again; it never makes a new key on its own
    /// (that would silently present an identity the node never approved).
    @Test func aMissingKeyIsReportedNotRecreated() async throws {
        let fixture = try await DeviceFixture.make()
        let keys = DeviceKeys(primary: fixture.store, development: nil, preferredBackend: .software)
        let node = Node(
            id: NodeID(rawValue: "node-r"), displayName: "vh-test", endpoint: NodeEndpoint(host: "127.0.0.1", port: 9),
            pairing: .paired(serverSPKISHA256: fixture.server.spkiSHA256, deviceID: "gone", since: .now))
        let session = NodeSession(node: node, keys: keys, configuration: Fast.session())
        await session.start()
        // The session reports and stops before connecting: read its events up to the pairing request.
        let events: [NodeSession.Event] = await withSafetyBound { () -> [NodeSession.Event] in
            var seen: [NodeSession.Event] = []
            for await event in session.events {
                seen.append(event)
                if case .pairingRequired = event { break }
            }
            return seen
        } ?? []
        let offline = events.contains {
            if case .offline(let reason) = $0.status { reason.contains("missing") } else { false }
        }
        #expect(offline)
        #expect(events.contains { if case .pairingRequired = $0 { true } else { false } })
        #expect(try await keys.identity(for: "node-r") == nil)
        await session.stop()
    }
}
