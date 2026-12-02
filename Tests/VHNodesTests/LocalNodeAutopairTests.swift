import Foundation
import Synchronization
import Testing
import VHCore
import VHIdentity
@testable import VHNodes

/// Setting up this Mac's own server without a code: when it tries, that it approves only this Mac's request through
/// `vh`, and that a failed attempt leaves nothing behind. `vh` is ``LocalPairingTests/FakeVH``, the pairing connection
/// a ``FakePairer`` (no key is made, no socket opened), and the timeout runs on a ``ManualClock``. The approval itself
/// is the pairing ``LocalPairingTests`` covers; end to end it runs in `LiveLocalAutopairTests`.
@Suite final class LocalNodeAutopairTests: Sendable {
    private typealias FakeVH = LocalPairingTests.FakeVH

    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "LocalNodeAutopairTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let leases = Mutex<[CredentialLease]>([])

    private var registryURL: URL { directory.appending(path: "nodes.json") }

    deinit {
        for lease in leases.withLock({ $0 }) { lease.release() }
        try? FileManager.default.removeItem(at: directory)
    }

    /// The credential owner's registry and keys (no key is ever made: the pairer stands in for the Keychain).
    private func owner(_ nodes: [Node] = []) throws -> (NodeStore, DeviceKeys) {
        let lease = CredentialLease(forRegistry: registryURL, holder: "app")
        try lease.acquire()
        leases.withLock { $0.append(lease) }
        let store = NodeStore(fileURL: registryURL, lease: lease)
        for node in nodes { try store.add(node) }
        let keys = DeviceKeys(primary: DeviceIdentityStore(configuration: .init(
            namespace: "sh.vaulthalla.app.test.autopair.\(UUID().uuidString.lowercased())", keychain: .fileBased)),
            development: nil, preferredBackend: .software, lease: lease)
        return (store, keys)
    }

    private static func autopair(_ vh: FakeVH, pairer: FakePairer = FakePairer([])) -> LocalNodeAutopair {
        var autopair = LocalNodeAutopair(local: vh.pairing, deviceName: "Studio", appVersion: "0.5.0",
                                         isThisMac: { ["127.0.0.1", "localhost", "studio.local"].contains($0) })
        autopair.pairer = pairer.pairer
        autopair.clock = ManualClock().time  // never moves: no attempt here may end by timing out
        return autopair
    }

    private static func node(_ host: String, port: UInt16 = 36972, serverNodeID: String? = nil,
                             pairing: PairingState = .unpaired) -> Node {
        Node(id: .local(), displayName: host, endpoint: NodeEndpoint(host: host, port: port), pairing: pairing,
             serverNodeID: serverNodeID)
    }

    /// Worth: the cheap check that runs often: this Mac's server already saved (any state) or removed by the person
    /// means no attempt.
    @Test func decidesFromTheRegistryAlone() {
        let isThisMac: (String) -> Bool = { $0 == "studio.local" }
        #expect(LocalNodeAutopair.decide(nodes: [], declined: false, isThisMac: isThisMac) == .pair)
        #expect(LocalNodeAutopair.decide(nodes: [Self.node("vh-storage")], declined: false, isThisMac: isThisMac) == .pair)
        // A node at an address of this Mac is the person's, paired or not (a dev instance on another port too).
        let mine = Self.node("studio.local", port: 37072, pairing: .revoked(at: .now))
        #expect(LocalNodeAutopair.decide(nodes: [Self.node("vh-storage"), mine], declined: true, isThisMac: isThisMac)
            == .known(mine.id))
        #expect(LocalNodeAutopair.decide(nodes: [], declined: true, isThisMac: isThisMac) == .skip(.declined))
    }

    /// Worth: `run` honours the decision: `vh` isn't even started when the server is saved.
    @Test func runsNothingWhenThisMacsServerIsSaved() async throws {
        let vh = FakeVH(["device pair --json": LocalPairingTests.opened()])
        let local = Self.node("localhost")
        let (store, keys) = try owner([local])
        #expect(await Self.autopair(vh).run(store: store, keys: keys, declined: false) == .alreadyKnown(local.id))
        #expect(vh.calls.isEmpty)
    }

    /// Worth: once the person removed this Mac's server, it is never added back on its own.
    @Test func runsNothingOnceThePersonRemovedIt() async throws {
        let vh = FakeVH(["device pair --json": LocalPairingTests.opened()])
        let (store, keys) = try owner()
        #expect(await Self.autopair(vh).run(store: store, keys: keys, declined: true) == .skipped(.declined))
        #expect(vh.calls.isEmpty)
    }

    /// Worth: only the credential owner pairs (design/architecture.md §3): a consumer process never opens a window.
    @Test func aConsumerNeverPairs() async throws {
        let vh = FakeVH(["device pair --json": LocalPairingTests.opened()])
        let consumer = NodeStore(fileURL: registryURL)
        let keys = DeviceKeys(primary: DeviceIdentityStore(configuration: .init(
            namespace: "sh.vaulthalla.app.test.autopair.consumer", keychain: .fileBased)), development: nil)
        #expect(await Self.autopair(vh).run(store: consumer, keys: keys, declined: false) == .skipped(.notOwner))
        #expect(vh.calls.isEmpty)
    }

    /// Worth: `vh`'s refusal reaches the person in its words and no node is saved.
    @Test func whatVHRefusesFailsAndChangesNothing() async throws {
        let message = "permission denied: this user is not in the 'vaulthalla' group"
        let vh = FakeVH(["device pair --json": .init(status: 77, stdout: "", stderr: message)])
        let (store, keys) = try owner()
        let outcome = await Self.autopair(vh).run(store: store, keys: keys, declined: false)
        #expect(outcome == .failed(message))
        #expect(try store.reload().isEmpty)
    }

    /// Worth: a server saved under a DNS name is recognised by its install id: no duplicate, and the window closed.
    @Test func theServersInstallIDFindsItUnderAnotherAddress() async throws {
        let vh = FakeVH(["device pair --json": LocalPairingTests.opened(nodeID: "node-1")])
        let saved = Self.node("studio.example.com", serverNodeID: "node-1")
        let (store, keys) = try owner([saved])
        #expect(await Self.autopair(vh).run(store: store, keys: keys, declined: false) == .alreadyKnown(saved.id))
        #expect(try store.reload() == [saved])
        #expect(vh.calls == [["device", "pair", "--json"], ["device", "pair", "--close"]], "the window was closed")
    }

    /// Worth: a listener that isn't up fails before a node is saved, and the window is closed.
    @Test func aListenerThatIsntListeningLeavesNoNode() async throws {
        let vh = FakeVH(["device pair --json": LocalPairingTests.opened(listening: false)])
        let (store, keys) = try owner()
        let outcome = await Self.autopair(vh).run(store: store, keys: keys, declined: false)
        #expect(outcome.isFailure)
        #expect(try store.reload().isEmpty)
        #expect(vh.calls.last == ["device", "pair", "--close"])
    }

    /// Worth: the happy path the live test runs end to end: pinned to the key `vh` named, this Mac's own request
    /// approved with its code, the node saved as paired under the server's name, and the window closed.
    @Test func approvesThisMacsRequestThroughVHAndSavesThePairedNode() async throws {
        let serverPin = Data(repeating: 0x5a, count: 32)
        let code = try PairingCode(serverSPKISHA256: serverPin, deviceSPKISHA256: Data(repeating: 0xab, count: 32),
                                   deviceNonce: PairingCode.makeNonce(), serverNonce: PairingCode.makeNonce())
        let pairer = FakePairer([
            .connecting, .awaitingApproval(code: code),
            .approved(nodeID: "node-1", nodeName: " Mac Studio ", deviceID: FakePairer.deviceID, serverSPKI: serverPin),
        ])
        let vh = FakeVH(["device pair --json": LocalPairingTests.opened(nodeID: "node-1"),
                         "device pending": .init(status: 0, stdout: """
                         {"requests": [{"request_id": "r-other", "device_id": "\(String(repeating: "cd", count: 32))",
                                        "code_choices": ["\(code.digits)"]},
                                       {"request_id": "r-1", "device_id": "\(FakePairer.deviceID)",
                                        "code_choices": ["111111", "\(code.digits)", "222222"]}]}
                         """)])
        let (store, keys) = try owner()
        let id = NodeID(rawValue: "local-new")
        var autopair = Self.autopair(vh, pairer: pairer)
        autopair.newNodeID = { id }

        #expect(await autopair.run(store: store, keys: keys, declined: false) == .paired(id, name: "Mac Studio"))
        let saved = try #require(try store.reload().first)
        guard case .paired(let pin, let deviceID, _) = saved.pairing else {
            throw TestFailure("not paired: \(saved.pairing)")
        }
        #expect(pin == serverPin && deviceID == FakePairer.deviceID && saved.serverNodeID == "node-1")
        #expect(saved.endpoint == NodeEndpoint(host: "127.0.0.1", port: 36972))
        #expect(pairer.started.withLock { $0.map(\.expectedServerSPKI) } == [serverPin], "pinned to vh's key")
        #expect(vh.calls == [["device", "pair", "--json"], ["device", "pending", "--json"],
                             ["device", "approve", "r-1", "--code", code.digits], ["device", "pair", "--close"]])
        #expect(pairer.deleted.withLock { $0 }.isEmpty)
    }

    /// Worth: a pairing that fails after the node was saved removes the node and deletes the key made for it, and
    /// closes the window: nothing half set up is left.
    @Test func anUnreachableListenerLeavesNoNodeAndNoKey() async throws {
        let vh = FakeVH(["device pair --json": LocalPairingTests.opened(port: 9)])
        let pairer = FakePairer([.connecting, .failed(.unreachable(endpoint: "127.0.0.1:9"))])
        let (store, keys) = try owner()
        let id = NodeID(rawValue: "local-unreachable")
        var autopair = Self.autopair(vh, pairer: pairer)
        autopair.newNodeID = { id }
        let outcome = await autopair.run(store: store, keys: keys, declined: false)
        #expect(outcome == .failed(PairingFailure.unreachable(endpoint: "127.0.0.1:9").message))
        #expect(pairer.started.withLock { $0.map(\.endpoint) } == [NodeEndpoint(host: "127.0.0.1", port: 9)])
        #expect(try store.reload().isEmpty)
        #expect(pairer.deleted.withLock { $0 } == [id.rawValue], "the key made for the attempt was deleted")
        #expect(pairer.cancelled.withLock { $0 } == 1, "the pairing connection was closed")
        #expect(vh.calls.last == ["device", "pair", "--close"])
    }

    /// Worth: a `vh` that never returns (a wedged daemon) can't hold the attempt past its timeout, and leaves no node.
    @Test func aHungVHTimesOut() async throws {
        let clock = ManualClock()
        let vh = LocalPairing { _ in
            try await clock.sleep(for: .seconds(3600))
            return .init(status: 0, stdout: "")
        }
        let (store, keys) = try owner()
        var autopair = LocalNodeAutopair(local: vh, deviceName: "Studio", appVersion: "0.5.0",
                                         isThisMac: { _ in false }, timeout: .seconds(90))
        autopair.clock = clock.time
        let running = Task { await autopair.run(store: store, keys: keys, declined: false) }
        try await clock.waitForSleepers(2, "the hung vh and the timeout")
        clock.advance(by: .seconds(90))
        #expect(await running.value == .failed("this Mac's server didn't finish pairing in time."))
        #expect(try store.reload().isEmpty)
    }
}

/// The autopair's pairing connection, scripted: no key is made and no socket opened. Records what it was started with,
/// the keys it was asked to delete and how often it was stopped.
final class FakePairer: Sendable {
    static let deviceID = String(repeating: "ab", count: 32)

    let script: [PairingClient.State]
    let started = Mutex<[PairingClient.Configuration]>([])
    let deleted = Mutex<[String]>([])
    let cancelled = Mutex(0)

    init(_ script: [PairingClient.State]) { self.script = script }

    var pairer: LocalNodeAutopair.Pairer {
        LocalNodeAutopair.Pairer(
            start: { [self] _, _, configuration in
                started.withLock { $0.append(configuration) }
                let (states, continuation) = AsyncStream.makeStream(of: PairingClient.State.self)
                for state in script { continuation.yield(state) }
                continuation.finish()
                return .init(deviceID: Self.deviceID, states: states, cancel: { [self] in
                    cancelled.withLock { $0 += 1 }
                })
            },
            deleteKey: { [self] _, nodeTag in deleted.withLock { $0.append(nodeTag) } })
    }
}
