import CryptoKit
import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
import VHIdentity
@testable import VHNodes
@testable import VHTransport

/// A node for an AI app's own pairing: this Mac's Device session (`ScriptedNode` answering `device.pairing.*`,
/// `device.approval.*`, `device.revoke` as docs/reference/device-approvals.md describes), and the new key's side
/// (``FakeDevice``), which computes its code with the real `PairingCode` from the nonces and the server key it sees.
final class FakePairingNode: Sendable {
    struct Request: Sendable {
        var id: String
        var deviceID: String
        var name: String
        /// The code the node shows, from the node's own view of both keys.
        var code: String
        var approvalKey: Bool
        var requestedScope: String?
        var state: String = "pending"
    }

    struct State: Sendable {
        var window = false
        var requests: [Request] = []
        var devices: [String: Bool] = [:]  // device id → revoked
        /// Scopes (server 1.23): announced, and each device's.
        var scopes = false
        var deviceScopes: [String: String] = [:]
        /// The target of the last step-up asked for: the approval key must sign exactly it.
        var stepUpTarget: String?
        var grantedTarget: String?
        var granted = false
        /// A relay on the new key's leg: it sees another server key, so its code differs.
        var relay = false
        /// The step-up offers a console approval only (no approval key registered for this Mac).
        var consoleOnly = false
        /// The new key's side never hears of the approval (the node stops answering after it).
        var silentAfterApproval = false
        /// `device.revoke` can't reach the node.
        var offline = false
        var requestsCarryApprovalKey = false
        /// A node that announces scopes but approves without applying the one asked.
        var ignoresScope = false
        /// A super admin's session: `may_pair_for_others`, and windows opened for another account (`user_id`).
        var mayPairForOthers = false
        /// The account the open window pairs into (1: this Mac's own, "cooper").
        var windowOwner: Int64 = 1
        /// A node whose step-up target names another account than the window's.
        var targetUser: Int64?
    }

    static let accounts: [Int64: String] = [1: "cooper", 5: "alice"]

    let session = ScriptedNode()
    let state = Mutex(State())
    let serverPin = Data(SHA256.hash(data: Data("server key".utf8)))
    let serverNodeID = "srv-node-1"
    let macDeviceID: String
    let approvalKey = SoftwareApprovalKey()
    /// Fires when the new key's side is asked for the outcome and has none to give (``State/silentAfterApproval``).
    let deviceAwaitsOutcome = Beacon()

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    var snapshot: State { state.withLock { $0 } }

    var record: Node {
        Node(id: NodeID(rawValue: "node-a"), displayName: "nas", endpoint: NodeEndpoint(host: "127.0.0.1", port: 9),
             pairing: .paired(serverSPKISHA256: serverPin, deviceID: macDeviceID, since: .now), isNamedByUser: true,
             serverNodeID: serverNodeID)
    }

    init(macDeviceID: String) {
        self.macDeviceID = macDeviceID
        @Sendable func window(_ state: State) -> JSONValue {
            ["owner_id": .integer(state.windowOwner), "owner_name": .string(Self.accounts[state.windowOwner] ?? "?"),
             "opened_by": 1, "opened_at": 1_790_000_000, "expires_at": 1_790_000_600]
        }
        session.answer("device.pairing.open") { [self] json in
            if let user = json["user_id"]?.integerValue {
                guard snapshot.mayPairForOthers else { return .refuse("only a super admin pairs for others", code: "denied") }
                guard !snapshot.window else { return .refuse("your pairing window is open", code: "conflict") }
                set { $0.windowOwner = user }
            } else {
                set { $0.windowOwner = 1 }
            }
            set { $0.window = true }
            return .ok(["window": window(snapshot), "server_time": 1_790_000_000, "port": 36972, "remote": true,
                        "may_pair_for_others": .bool(snapshot.mayPairForOthers)])
        }
        session.answer("device.pairing.close") { [self] _ in
            set { $0.window = false }
            return .ok(["closed": true])
        }
        session.answer("device.pairing.pending") { [self] _ in
            let requests = snapshot.requests.filter { $0.state == "pending" }.map { request -> JSONValue in
                let choices = ["111111", request.code, "222222"].map(JSONValue.string)
                return ["request_id": .string(request.id), "name": .string(request.name), "platform": "macOS",
                        "app_version": "test", "source_ip": "127.0.0.1", "device_id": .string(request.deviceID),
                        "code_choices": .array(choices), "approval_key_present": .bool(request.approvalKey),
                        "requested_scope": request.requestedScope.map(JSONValue.string) ?? .null,
                        "owner_id": .integer(snapshot.windowOwner),
                        "created_at": 1_790_000_000, "expires_at": 1_790_000_600]
            }
            return .ok(["window": snapshot.window ? window(snapshot) : .null, "requests": .array(requests),
                        "server_time": 1_790_000_000, "may_pair_for_others": .bool(snapshot.mayPairForOthers)])
        }
        session.answer("device.pairing.deny") { [self] json in
            let id = json["request_id"]?.stringValue
            set { state in for i in state.requests.indices where state.requests[i].id == id { state.requests[i].state = "denied" } }
            return .ok(["denied": true])
        }
        session.answer("device.approval.challenge") { [self] json in
            guard let target = json["target"]?.stringValue, let family = json["family"]?.stringValue,
                  let payload = DeviceApproval.payload(approvalContext, challenge: Self.challenge, family: family,
                                                       target: target, expiresAt: 1_790_000_120)
            else { return .refuse("bad challenge", code: "invalid") }
            return .ok(["challenge_id": "c1", "challenge": .string(Hex.encode(Self.challenge)),
                        "payload_b64": .string(payload.base64EncodedString()), "family": .string(family),
                        "target": .string(target), "expires_at": 1_790_000_120])
        }
        session.answer("device.approval.submit") { [self] json in
            guard let target = snapshot.stepUpTarget,
                  let payload = DeviceApproval.payload(approvalContext, challenge: Self.challenge, family: "device.trust",
                                                       target: target, expiresAt: 1_790_000_120),
                  let der = json["signature_b64"]?.stringValue.flatMap({ Data(base64Encoded: $0) }),
                  let signature = try? P256.Signing.ECDSASignature(derRepresentation: der),
                  approvalKey.key.publicKey.isValidSignature(signature, for: payload)
            else { return .refuse("the signature doesn't verify", code: "invalid") }
            set { $0.granted = true; $0.grantedTarget = target }
            return .ok(["family": "device.trust", "target": .string(target), "expires_at": 1_790_000_420])
        }
        session.answer("device.pairing.approve") { [self] json in
            let id = json["request_id"]?.stringValue ?? ""
            guard let request = snapshot.requests.first(where: { $0.id == id && $0.state == "pending" }) else {
                return .refuse("no such request", code: "not_found")
            }
            let current = snapshot
            // The scope: what was asked by default, never wider; a narrower one is bound into the step-up's target.
            let order = ["read", "write", "destructive"]
            let asked = request.requestedScope ?? "destructive"
            let scope = current.scopes ? (json["scope"]?.stringValue ?? asked) : nil
            if let scope, (order.firstIndex(of: scope) ?? 9) > (order.firstIndex(of: asked) ?? 9) {
                return .refuse("wider than asked", code: "invalid")
            }
            // Into another account: the approval names the window's account, and the target ends with it.
            let owner = current.windowOwner
            let named = json["user_id"]?.integerValue
            if owner != 1 ? named != owner : named != nil { return .refuse("user_id must name the window's account", code: "invalid") }
            let user = owner != 1 ? ":user:\(current.targetUser ?? owner)" : ""
            let target = Self.target(request) + (scope.map { $0 == "destructive" ? "" : ":\($0)" } ?? "") + user
            guard current.granted, current.grantedTarget == target else {
                set { $0.stepUpTarget = target }
                let methods: [String] = current.consoleOnly ? ["console_approval"] : ["device_approval", "console_approval"]
                return .fail(.stepUpRequired(WsStepUp(family: "device.trust", target: target, methods: methods),
                                             message: "approve"))
            }
            set { $0.granted = false; $0.grantedTarget = nil }  // a target-bound grant is spent by one use
            guard json["code"]?.stringValue == request.code else {
                set { state in for i in state.requests.indices where state.requests[i].id == id { state.requests[i].state = "denied" } }
                return .refuse("wrong code", code: "invalid")
            }
            set { state in
                for i in state.requests.indices where state.requests[i].id == id { state.requests[i].state = "approved" }
                state.devices[request.deviceID] = false
                if let scope { state.deviceScopes[request.deviceID] = state.ignoresScope ? "destructive" : scope }
            }
            return .ok(["device": device(request.deviceID, name: request.name, owner: owner)])
        }
        session.answer("device.list") { [self] _ in
            .ok(["devices": .array(snapshot.devices.map { id, revoked in device(id, name: "x", revoked: revoked) })])
        }
        session.answer("device.scope.set") { [self] json in
            let id = json["device_id"]?.stringValue ?? "", scope = json["scope"]?.stringValue ?? ""
            guard snapshot.scopes else { return .fail(.unknownCommand("device.scope.set")) }
            guard snapshot.devices[id] == false, let current = snapshot.deviceScopes[id] else {
                return .refuse("no such device", code: "not_found")
            }
            let order = ["read", "write", "destructive"]
            if (order.firstIndex(of: scope) ?? 0) > (order.firstIndex(of: current) ?? 0) {
                let target = "device.scope.set:7:\(scope)"
                guard snapshot.granted, snapshot.grantedTarget == target else {
                    set { $0.stepUpTarget = target }
                    return .fail(.stepUpRequired(WsStepUp(family: "device.trust", target: target,
                                                          methods: ["device_approval", "console_approval"]),
                                                 message: "approve"))
                }
                set { $0.granted = false; $0.grantedTarget = nil }
            }
            set { $0.deviceScopes[id] = scope }
            return .ok(["device": device(id, name: "x")])
        }
        session.answer("device.revoke") { [self] json in
            let id = json["device_id"]?.stringValue ?? ""
            if snapshot.offline { return .fail(.disconnected) }
            guard snapshot.devices[id] == false else { return .refuse("no such device", code: "not_found") }
            set { $0.devices[id] = true }
            return .ok(["device": device(id, name: "x", revoked: true)])
        }
    }

    var approvalContext: ApprovalContext {
        ApprovalContext(nodeID: serverNodeID, serverSPKISHA256: serverPin,
                        deviceSPKISHA256: DeviceApproval.hex(macDeviceID)!)
    }

    static let challenge = Data(repeating: 0x42, count: 32)
    static func target(_ request: Request) -> String { "device.pairing.approve:\(request.id):\(request.deviceID):digest" }

    func device(_ id: String, name: String, revoked: Bool = false, owner: Int64 = 1) -> JSONValue {
        let scope = snapshot.deviceScopes[id]
        return ["id": 7, "device_id": .string(id), "user_id": .integer(owner),
                "user_name": .string(Self.accounts[owner] ?? "?"), "name": .string(name),
                "platform": "macOS", "app_version": "test", "previous_device_id": .null, "approved_by": 1,
                "created_at": 1_790_000_000, "last_seen_at": .null, "last_ip": .null,
                "revoked_at": revoked ? 1_790_000_100 : .null, "revoked": .bool(revoked),
                "scope": scope.map(JSONValue.string) ?? (snapshot.scopes ? "destructive" : .null)]
    }

    /// The new key's request, as `device.pair.request` + `device.pair.confirm` leave it.
    func addRequest(deviceID: String, name: String, code: String, scope: DeviceScope?) {
        set { state in
            state.requests.append(Request(id: "req-\(state.requests.count + 1)", deviceID: deviceID, name: name,
                                          code: code, approvalKey: state.requestsCarryApprovalKey,
                                          requestedScope: state.scopes ? scope?.rawValue : nil))
        }
    }

    func requestState(_ deviceID: String) -> String? {
        snapshot.requests.last { $0.deviceID == deviceID }?.state
    }
}

/// The new key's side of pairing against ``FakePairingNode``. Each state is made when the exchange asks for the next
/// one, so the third ask is the exchange waiting for the outcome after this Mac approved (step 6): no polling.
struct FakeDevice: AgentPairingDevice {
    let node: FakePairingNode

    private final class Steps: Sendable {
        let count = Mutex(0)
        func next() -> Int {
            count.withLock { count in
                defer { count += 1 }
                return count
            }
        }
    }

    func pair(identity: DeviceIdentity, endpoint: NodeEndpoint, serverPin: Data, deviceName: String,
              appVersion: String, scope: DeviceScope?) -> AsyncStream<PairingClient.State> {
        let steps = Steps()
        let node = node
        return AsyncStream {
            switch steps.next() {
            case 0:
                return .connecting
            case 1:
                let deviceNonce = PairingCode.makeNonce(), serverNonce = PairingCode.makeNonce()
                let seen = node.snapshot.relay ? Data(repeating: 1, count: 32) : serverPin
                let shown = try! PairingCode(serverSPKISHA256: seen, deviceSPKISHA256: identity.spkiSHA256,
                                             deviceNonce: deviceNonce, serverNonce: serverNonce)
                let nodes = try! PairingCode(serverSPKISHA256: node.serverPin, deviceSPKISHA256: identity.spkiSHA256,
                                             deviceNonce: deviceNonce, serverNonce: serverNonce)
                node.addRequest(deviceID: identity.deviceID, name: deviceName, code: nodes.digits, scope: scope)
                return .awaitingApproval(code: shown)
            case 2:
                switch node.requestState(identity.deviceID) {
                case "approved" where !node.snapshot.silentAfterApproval:
                    return .approved(nodeID: node.serverNodeID, nodeName: "nas", deviceID: identity.deviceID,
                                     serverSPKI: serverPin)
                case "denied":
                    return .denied
                default:
                    // Nothing to say: wait until the exchange gives up (its task is cancelled).
                    node.deviceAwaitsOutcome.fire()
                    _ = await Beacon().wait(upTo: .seconds(30))
                    return nil
                }
            default:
                return nil
            }
        }
    }
}

/// An AI app's own pairing (``AgentPairing``, ``AgentPairings``) against ``FakePairingNode``, with keys in memory and
/// the exchange's timeout on a ``SteppedClock``. The time limit is a backstop; every wait is on a signal.
@Suite(.timeLimit(.minutes(1))) struct AgentPairingTests {
    let client = AgentClient.claudeCode
    var tag: String { AgentIdentity.keyTag(node: NodeID(rawValue: "node-a"), client: client) }

    static let timeout = Duration.seconds(180)

    /// Pairs with a fresh fake node, keys and registry, then runs `check`. `during` runs alongside the pairing, with
    /// the clock its timeout runs on.
    private func run(_ setup: (FakePairingNode) -> Void = { _ in }, scope: DeviceScope? = nil,
                     during: @Sendable (FakePairingNode, SteppedClock) async -> Void = { _, _ in },
                     _ check: (FakePairingNode, TestRegistry, DeviceKeys, Result<AgentIdentity, AgentPairing.Failure>)
                         async throws -> Void) async throws {
        let shared = try await DeviceFixture.make()
        try await TestRegistry.with { registry in
            let fake = FakePairingNode(macDeviceID: shared.device.deviceID)
            setup(fake)
            _ = try registry.owner.add(fake.record)
            let keys = registry.ownerKeys(shared.store)
            let clock = SteppedClock()
            var configured = AgentPairing(keys: keys, session: fake.session, signer: fake.approvalKey,
                                          device: FakeDevice(node: fake))
            configured.timeout = Self.timeout
            configured.clock = ClockTime(clock)
            let pairing = configured
            let pairings = AgentPairings(store: registry.owner, keys: keys)
            let id = fake.record.id
            async let pairingOutcome = pairings.pair(id, client: client, using: pairing, macName: "Cooper's Mac",
                                                     appVersion: "test", scope: scope)
            await during(fake, clock)
            let outcome = await pairingOutcome
            try await check(fake, registry, keys, outcome)
        }
    }

    /// The owner's bookkeeping; the app's own one-shot session reaches the same fake node (unreachable while it is
    /// offline) and records whose key it presented.
    static func pairings(_ registry: TestRegistry, _ keys: DeviceKeys, _ fake: FakePairingNode,
                         presented: Shared<[String]> = Shared([])) -> AgentPairings {
        var pairings = AgentPairings(store: registry.owner, keys: keys)
        pairings.ownSession = { credentials, _ in
            presented.value.append(credentials.identity.deviceID)
            return fake.session
        }
        return pairings
    }

    /// Nothing left on this Mac or the node: no key, no record, no live request or device, the window closed.
    private func expectNothingLeft(_ fake: FakePairingNode, _ registry: TestRegistry, _ keys: DeviceKeys) async throws {
        #expect(try await keys.identity(for: tag) == nil, "the new key is deleted")
        #expect(try registry.consumer.reload().first?.agentIdentities.isEmpty == true)
        let state = fake.snapshot
        #expect(!state.window, "the window is closed")
        #expect(!state.requests.contains { $0.state == "pending" }, "no request is left pending")
        #expect(!state.devices.values.contains(false), "no device of the new key is left live")
    }

    /// Worth: the whole exchange leaves the app a key and a device of its own (never this Mac's), approved with one
    /// approval-key signature, and saved in the node's record.
    @Test func theWholeExchangeMakesADeviceOfItsOwn() async throws {
        try await run { fake, registry, keys, outcome in
            let identity = try outcome.get()
            #expect(identity.deviceName == "Claude Code on Cooper's Mac")
            #expect(identity.serverSPKISHA256 == fake.serverPin)
            let key = try #require(try await keys.identity(for: tag))
            #expect(key.deviceID == identity.deviceID && key.deviceID != fake.macDeviceID)
            #expect(identity.certificate == key.certificateDER)
            let saved = try #require(try registry.consumer.reload().first)
            #expect(saved.agentIdentities["claude-code"] == identity)
            #expect(fake.snapshot.devices[identity.deviceID] == false)
            #expect(!fake.snapshot.window)
            // One approval key signature, on the step-up; the request carried no approval key.
            #expect(fake.session.count(of: "device.approval.submit") == 1)
            #expect(fake.session.count(of: "device.pairing.approve") == 2)
            #expect(fake.snapshot.requests.allSatisfy { !$0.approvalKey })
        }
    }

    /// Worth: a code that differs (something sits between the new key and the node) is denied, never approved.
    @Test func aCodeMismatchIsDeniedAndLeavesNothing() async throws {
        try await run({ $0.set { $0.relay = true } }) { fake, registry, keys, outcome in
            #expect(outcome == .failure(.codeMismatch))
            #expect(fake.session.count(of: "device.pairing.approve") == 0, "nothing was approved")
            #expect(fake.snapshot.requests.last?.state == "denied")
            try await expectNothingLeft(fake, registry, keys)
        }
    }

    /// Worth: a node that only offers a console approval ends the pairing cleanly instead of stranding a request.
    @Test func noApprovalKeyOnTheNodeLeavesNothing() async throws {
        try await run({ $0.set { $0.consoleOnly = true } }) { fake, registry, keys, outcome in
            #expect(outcome == .failure(.noApprovalKey))
            #expect(fake.snapshot.requests.last?.state == "denied")
            try await expectNothingLeft(fake, registry, keys)
        }
    }

    /// Worth: a request carrying an approval key isn't the app's (which never registers one) and is refused.
    @Test func aRequestCarryingAnApprovalKeyIsRefused() async throws {
        try await run({ $0.set { $0.requestsCarryApprovalKey = true } }) { fake, registry, keys, outcome in
            guard case .failure(.unexpectedRequest) = outcome else { Issue.record("\(outcome)"); return }
            try await expectNothingLeft(fake, registry, keys)
        }
    }

    /// Worth: when the new key's side never hears of an approval the node made, the timeout revokes that device, so
    /// no approved key is left behind.
    @Test func aTimedOutApprovalRevokesWhatTheNodeApproved() async throws {
        try await run({ $0.set { $0.silentAfterApproval = true } }, during: { fake, clock in
            // The node approved and the exchange waits for the outcome; then the whole timeout passes. (The clock moves
            // whatever the signals say, so a missing one fails the test instead of leaving the pairing waiting.)
            let parked = await fake.deviceAwaitsOutcome.wait()
            let timing = await clock.whenSleepers(1).wait()
            clock.advance(by: Self.timeout)
            #expect(parked, "the exchange waits for the new key's side")
            #expect(timing, "the timeout is running")
        }) { fake, registry, keys, outcome in
            #expect(outcome == .failure(.timedOut))
            #expect(fake.session.count(of: "device.revoke") == 1, "the device the node approved is revoked")
            try await expectNothingLeft(fake, registry, keys)
        }
    }

    /// Worth: only the credential owner pairs; a consumer is refused before anything reaches the node.
    @Test func aConsumerCantPair() async throws {
        let shared = try await DeviceFixture.make()
        let fake = FakePairingNode(macDeviceID: shared.device.deviceID)
        let pairing = AgentPairing(keys: TestRegistry.consumerKeys(shared.store), session: fake.session,
                                   signer: fake.approvalKey, device: FakeDevice(node: fake))
        #expect(await pairing.pair(fake.record, client: client, macName: "Mac", appVersion: "t") == .failure(.notOwner))
        #expect(fake.session.count(of: "device.pairing.open") == 0)
    }

    /// Worth: removing while the node is unreachable deletes the key now and queues the revocation, which a retry
    /// delivers once the node is back.
    @Test func removalRevokesOrQueuesAndRetries() async throws {
        try await run { fake, registry, keys, outcome in
            let identity = try outcome.get()
            let presented = Shared<[String]>([])
            let pairings = Self.pairings(registry, keys, fake, presented: presented)
            fake.set { $0.offline = true }
            let removal = await pairings.remove(client, from: fake.record.id, macSession: fake.session)
            guard case .queued = removal else { Issue.record("\(removal)"); return }
            #expect(presented.value == [identity.deviceID], "the app's own session was tried with its own key")
            // The key is gone now; the revocation waits in the record.
            #expect(try await keys.identity(for: tag) == nil)
            var saved = try #require(try registry.consumer.reload().first)
            #expect(saved.agentIdentities.isEmpty)
            #expect(saved.pendingAgentRevocations.map(\.deviceID) == [identity.deviceID])
            #expect(await pairings.retryPending(on: fake.record.id, macSession: fake.session).count == 1)

            fake.set { $0.offline = false }
            #expect(await pairings.retryPending(on: fake.record.id, macSession: fake.session).isEmpty)
            saved = try #require(try registry.consumer.reload().first)
            #expect(saved.pendingAgentRevocations.isEmpty)
            #expect(fake.snapshot.devices[identity.deviceID] == true, "revoked on the node")
            #expect(await pairings.remove(client, from: fake.record.id, macSession: fake.session) == .nothingToRemove)
        }
    }

    /// Worth: removing on a reachable node revokes the device at once and queues nothing.
    @Test func removalOnAReachableNodeRevokesAtOnce() async throws {
        try await run { fake, registry, keys, outcome in
            let identity = try outcome.get()
            let pairings = Self.pairings(registry, keys, fake)
            #expect(await pairings.remove(client, from: fake.record.id, macSession: fake.session) == .revoked)
            #expect(fake.snapshot.devices[identity.deviceID] == true)
            #expect(try await keys.identity(for: tag) == nil)
            #expect(try registry.consumer.reload().first?.pendingAgentRevocations.isEmpty == true)
        }
    }

    /// Worth: removing the node names the apps' devices it couldn't revoke and still deletes their keys.
    @Test func removingTheNodeNamesWhatCouldntBeRevoked() async throws {
        try await run { fake, registry, keys, outcome in
            let identity = try outcome.get()
            fake.set { $0.offline = true }
            let last = try #require(try registry.consumer.reload().first)
            let left = await Self.pairings(registry, keys, fake).revokeAll(of: last, macSession: fake.session)
            #expect(left == [identity.deviceName])
            #expect(try await keys.identity(for: tag) == nil)
        }
    }

    // MARK: - Scopes

    private static func scoped(_ fake: FakePairingNode) {
        fake.set { $0.scopes = true }
        fake.session.capabilities.withLock { $0["device.scope"] = .yes }
    }

    /// Worth: the scope asked for is bound into what the approval key signs, and the node's report is what counts.
    @Test func asksForTheScopeAndApprovesWithItBound() async throws {
        try await run(Self.scoped, scope: .read) { fake, registry, keys, outcome in
            let identity = try outcome.get()
            #expect(identity.scope == .read)
            #expect(fake.snapshot.requests.last?.requestedScope == "read", "the request asked for read")
            #expect(fake.session.payloads(of: "device.pairing.approve").last?["scope"] == "read")
            #expect(fake.snapshot.stepUpTarget?.hasSuffix(":read") == true, "the approval key signed the scoped target")
            #expect(fake.snapshot.deviceScopes[identity.deviceID] == "read")
            #expect(try registry.consumer.reload().first?.agentIdentities["claude-code"]?.scope == .read)
            // The node's report is what counts.
            let report = await AgentScopes.report(deviceIDs: [identity.deviceID], via: fake.session)
            #expect(report[identity.deviceID] == .scoped(.read))
            fake.set { $0.deviceScopes[identity.deviceID] = "write" }
            #expect(await AgentScopes.report(deviceIDs: [identity.deviceID], via: fake.session)[identity.deviceID]
                == .scoped(.write))
        }
    }

    /// Worth: a node without scopes pairs unscoped, sends nothing about scopes, and is reported as unable to limit.
    @Test func anOlderServerPairsUnscopedAndSaysItCantLimit() async throws {
        try await run({ $0.session.capabilities.withLock { $0["device.scope"] = .no } }, scope: .read) { fake, _, _, outcome in
            let identity = try outcome.get()
            #expect(identity.scope == nil)
            #expect(fake.snapshot.requests.last?.requestedScope == nil, "nothing about scopes is sent")
            #expect(fake.session.payloads(of: "device.pairing.approve").allSatisfy { $0["scope"] == nil })
            #expect(await AgentScopes.report(deviceIDs: [identity.deviceID], via: fake.session)[identity.deviceID]
                == .cannotLimit)
            #expect(await AgentScopes.set(.read, deviceID: identity.deviceID, current: nil, macSession: fake.session,
                                          signer: fake.approvalKey, context: fake.approvalContext) == .cannotLimit)
            #expect(fake.session.count(of: "device.scope.set") == 0)
        }
    }

    /// Worth: a node that approves wider than asked has the pairing undone.
    @Test func aNodeThatDoesntApplyTheScopeIsUndone() async throws {
        try await run({ Self.scoped($0); $0.set { $0.ignoresScope = true } }, scope: .read) { fake, registry, keys, outcome in
            guard case .failure(.scopeNotApplied) = outcome else { Issue.record("\(outcome)"); return }
            try await expectNothingLeft(fake, registry, keys)
        }
    }

    /// Worth: narrowing a scope needs no approval; widening needs the approval key, signed for exactly that change.
    @Test func narrowingIsOneClickWideningNeedsTheApprovalKey() async throws {
        try await run(Self.scoped, scope: .write) { fake, _, _, outcome in
            let id = try outcome.get().deviceID
            let submits = fake.session.count(of: "device.approval.submit")
            #expect(await AgentScopes.set(.read, deviceID: id, current: .write, macSession: fake.session,
                                          signer: nil, context: nil) == .changed(.read))
            #expect(fake.session.count(of: "device.approval.submit") == submits, "narrowing asks no approval")
            #expect(await AgentScopes.set(.read, deviceID: id, current: .read, macSession: fake.session,
                                          signer: nil, context: nil) == .unchanged)
            // Widening without the approval key: refused, nothing changed.
            #expect(await AgentScopes.set(.destructive, deviceID: id, current: .read, macSession: fake.session,
                                          signer: nil, context: nil) == .needsApprovalKey)
            #expect(fake.snapshot.deviceScopes[id] == "read")
            // With it: the step-up bound to the device and the new scope, signed once.
            #expect(await AgentScopes.set(.destructive, deviceID: id, current: .read, macSession: fake.session,
                                          signer: fake.approvalKey, context: fake.approvalContext) == .changed(.destructive))
            #expect(fake.snapshot.stepUpTarget == "device.scope.set:7:destructive")
            #expect(fake.session.count(of: "device.approval.submit") == submits + 1)
            #expect(fake.snapshot.deviceScopes[id] == "destructive")
        }
    }

    /// The bridge's side, as a consumer: its own key where it has one, this Mac's only by choice, never this Mac's
    /// because its own was refused.
    /// Worth: the bridge never presents this Mac's key in place of an app's refused own pairing.
    @Test func theReaderPresentsTheIdentityForItsClient() async throws {
        try await run { fake, registry, keys, outcome in
            let identity = try outcome.get()
            let consumer = TestRegistry.consumerKeys(keys.primary)
            var access = AgentAccess()
            let reader = { (client: AgentClient?) in
                CredentialReader(registry: registry.consumer, keys: consumer, client: client, access: { [access] in access })
            }
            let node = try #require(try registry.consumer.reload().first)

            // Its own pairing.
            let own = try await reader(.claudeCode).load(node)
            #expect(own.identity.deviceID == identity.deviceID && own.serverPin == fake.serverPin)
            // No client: this Mac's, as before.
            #expect(try await reader(nil).load(node).identity.deviceID == fake.macDeviceID)
            // Codex has none; by default (no choice recorded) it uses this Mac's.
            #expect(try await reader(.codex).load(node).identity.deviceID == fake.macDeviceID)
            // With own pairing chosen for Codex and none made, the node is unavailable to it.
            access.setOwnPairing(true, for: .codex)
            await #expect(throws: CredentialFailure.self) { try await reader(.codex).load(node) }
            access.setMacPairing(true, on: node.id, for: .codex)
            #expect(try await reader(.codex).load(node).identity.deviceID == fake.macDeviceID)

            // The node revoked Claude Code's own pairing: unavailable, even with this Mac's pairing chosen for it.
            var refused = node
            refused.agentIdentities["claude-code"]?.refusedAt = .now
            _ = try registry.owner.update(refused)
            access.setOwnPairing(false, for: .claudeCode)
            do {
                _ = try await reader(.claudeCode).load(refused)
                Issue.record("a refused own pairing must not fall back")
            } catch let error as CredentialFailure {
                guard case .unavailable(let reason) = error else { Issue.record("\(error)"); return }
                #expect(reason.contains("no longer accepts"))
            }
        }
    }
}

/// Records written before AI apps had their own pairings still decode, and one without them encodes as before.
@Suite struct AgentRecordCompatibilityTests {
    @Test func previousRecordsDecodeAndRoundTripUnchanged() throws {
        let previous = Data(#"""
            {"version":1,"nodes":[{"id":"node-a","displayName":"nas","endpoint":{"host":"10.0.0.2","port":36972},
            "pairing":{"paired":{"serverSPKISHA256":"WlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlo=",
            "deviceID":"abab","since":0}},"isNamedByUser":true,"serverNodeID":"srv"}]}
            """#.utf8)
        struct Envelope: Codable { var version: Int; var nodes: [Node] }
        let decoded = try JSONDecoder().decode(Envelope.self, from: previous)
        let node = try #require(decoded.nodes.first)
        #expect(node.agentIdentities.isEmpty && node.pendingAgentRevocations.isEmpty)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(node)) as? [String: Any]
        #expect(encoded?["agentIdentities"] == nil && encoded?["pendingAgentRevocations"] == nil)

        var paired = node
        paired.agentIdentities["codex"] = AgentIdentity(deviceID: "cd", deviceName: "Codex on Mac", certificate: Data([1]),
                                                        serverSPKISHA256: Data(repeating: 1, count: 32), pairedAt: .now)
        paired.pendingAgentRevocations = [PendingAgentRevocation(client: .claudeDesktop, deviceID: "ef",
                                                                 deviceName: "Claude on Mac", since: .now)]
        let again = try JSONDecoder().decode(Node.self, from: JSONEncoder().encode(paired))
        #expect(again == paired)
    }

    @Test func accessFilesFromTheOneClickVersionStillMeanThisMacsPairing() throws {
        let previous = try JSONDecoder().decode(AgentAccess.self, from: Data(#"{"version":1,"excluded":{"codex":["b"]}}"#.utf8))
        #expect(previous.usesMacPairing(NodeID(rawValue: "a"), for: .codex))
        #expect(!previous.prefersOwnPairing(.codex))
        var access = previous
        access.setOwnPairing(true, for: .codex)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(access)) as? [String: Any]
        #expect(written?["version"] as? Int == 2, "an older bridge refuses it instead of ignoring the choice")
        #expect(!access.usesMacPairing(NodeID(rawValue: "a"), for: .codex))
    }
}
