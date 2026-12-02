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

/// Collects a stream's elements so a test can wait for one that matches.
final class Recorder<Element: Sendable>: Sendable {
    private final class Storage: Sendable {
        let items = Mutex<[Element]>([])
    }

    private let storage = Storage()
    private let task = Mutex<Task<Void, Never>?>(nil)

    init(_ stream: AsyncStream<Element>) {
        let consumer = Task { [storage] in
            for await item in stream { storage.items.withLock { $0.append(item) } }
        }
        task.withLock { $0 = consumer }
    }

    deinit { task.withLock { $0?.cancel() } }

    var all: [Element] { storage.items.withLock { $0 } }

    /// Waits until an element after the first `skipping` matches; returns it, or nil after `timeout`.
    @discardableResult
    func first(after skipping: Int = 0, within timeout: Duration = .seconds(5),
               where predicate: @Sendable (Element) -> Bool) async -> Element? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let match = all.dropFirst(skipping).first(where: predicate) { return match }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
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

/// Fast settings so a suite stays well under its time budget.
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

    static func pairing(port: UInt16) -> PairingClient.Configuration {
        var configuration = PairingClient.Configuration(
            endpoint: NodeEndpoint(host: "127.0.0.1", port: port), deviceName: "Test Mac", appVersion: "0.1.0-test")
        configuration.statusPause = .milliseconds(50)
        configuration.immediateReply = .milliseconds(30)
        configuration.requestTimeout = .seconds(2)
        configuration.statusTimeout = .seconds(3)
        configuration.connectTimeout = .seconds(2)
        configuration.reconnectDelay = .milliseconds(50)
        return configuration
    }
}
