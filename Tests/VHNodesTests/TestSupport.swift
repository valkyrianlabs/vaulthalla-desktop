import Foundation
import Security
import Synchronization
import Testing
import VHCore
import VHIdentity
@testable import VHNodes

/// A node registry in a directory of its own, with its credential lease held: the test is the credential owner
/// (design/architecture.md §3). ``owner`` writes; ``consumer`` is the read-only view every other process gets.
final class TestRegistry: Sendable {
    let directory: URL
    let fileURL: URL
    let lease: CredentialLease
    let owner: NodeStore
    let consumer: NodeStore

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "vh-registry-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        fileURL = directory.appending(path: "nodes.json")
        lease = CredentialLease(forRegistry: fileURL, holder: "test")
        try lease.acquire()
        owner = NodeStore(fileURL: fileURL, lease: lease)
        consumer = NodeStore(fileURL: fileURL)
    }

    /// The owner's keys (they create, rotate and delete) and a consumer's (they only read), over one store.
    func ownerKeys(_ store: any DeviceIdentityStoring) -> DeviceKeys {
        DeviceKeys(primary: store, development: nil, preferredBackend: .software, lease: lease)
    }

    static func consumerKeys(_ store: any DeviceIdentityStoring) -> DeviceKeys {
        DeviceKeys(primary: store, development: nil, preferredBackend: .software)
    }

    func remove() {
        lease.release()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Runs `body` with a fresh registry, removed afterwards (also on failure).
    static func with<R>(_ body: (TestRegistry) async throws -> R) async throws -> R {
        let registry = try TestRegistry()
        defer { registry.remove() }
        return try await body(registry)
    }
}

extension NodeSession.Event {
    var status: NodeSession.Status? {
        if case .status(let status) = self { return status }
        return nil
    }

    var pairing: PairingState? {
        if case .recordChanged(let pairing, _) = self { return pairing }
        return nil
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Session settings for tests that build a ``NodeSession`` without connecting it (it stops before any socket: a
/// missing key, a consumer's refusal): no Bonjour or path monitoring, short bounds should one ever try.
enum Fast {
    static func session() -> NodeSession.Configuration {
        var configuration = NodeSession.Configuration()
        configuration.reconnect = .init(base: .milliseconds(20), cap: .milliseconds(80))
        configuration.connectTimeout = .seconds(2)
        configuration.requestTimeout = .seconds(2)
        configuration.routes = routes()
        return configuration
    }

    /// Endpoint selection without Bonjour or path monitoring, with short probes and a short floor between selections.
    static func routes() -> RouteSettings {
        var routes = RouteSettings()
        routes.bonjour = nil
        routes.pathChanges = nil
        routes.selector.probeTimeout = .seconds(1)
        routes.selector.overallTimeout = .seconds(2)
        routes.schedule.minimumInterval = .milliseconds(100)
        return routes
    }
}
