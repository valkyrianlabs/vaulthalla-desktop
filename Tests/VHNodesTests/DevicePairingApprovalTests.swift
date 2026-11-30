import CryptoKit
import Foundation
import Security
import Testing
import VHContract
import VHCore
@testable import VHNodes
@testable import VHTransport

/// Approving another device's pairing request from this Mac (issue #96): who is offered it, the request list as the
/// sheet shows it (with the stated boundary), and approve/decline against a node that answers as the server does
/// (``FakePairingNode``: the `device.trust` step-up answered by this Mac's approval key).
@MainActor
struct DevicePairingApprovalTests {
    static let macDeviceID = String(repeating: "ab", count: 32)
    static let account = DevicePairingApproval.Account(id: 1, name: "cooper", isActive: true, systemOnly: false)

    // MARK: Who may

    @Test func offeredOnlyWhenTheNodeSaysTheAccountAndThisMacMay() {
        typealias A = DevicePairingApproval
        func facts(paired: Bool = true, online: Bool = true, support: [WsCommand: ProtocolSupport] = [:],
                   account: A.Account? = Self.account, device: A.ThisDevice = .full) -> A.Facts {
            A.Facts(isPaired: paired, isOnline: online, commandSupport: support, account: account, thisDevice: device)
        }
        #expect(A.availability(facts()) == .available(account: Self.account))
        // Unknown command support (a node that hasn't negotiated) still offers it: the node then answers.
        #expect(A.availability(facts(support: [.devicePairingOpen: .yes, .devicePairingApprove: .unknown])).isAvailable)
        #expect(A.availability(facts(paired: false)) == .hidden(.notPaired))
        #expect(A.availability(facts(online: false)) == .hidden(.offline))
        #expect(A.availability(facts(support: [.devicePairingApprove: .no])) == .hidden(.olderNode))
        #expect(A.availability(facts(account: nil)) == .hidden(.waitingForNode))
        #expect(A.availability(facts(device: .unknown)) == .hidden(.waitingForNode))
        var system = Self.account
        system.systemOnly = true
        #expect(A.availability(facts(account: system)) == .hidden(.accountCannotPair))
        var inactive = Self.account
        inactive.isActive = false
        #expect(A.availability(facts(account: inactive)) == .hidden(.accountCannotPair))
        #expect(A.availability(facts(device: .limited("read"))) == .hidden(.limitedDevice))
        #expect(A.availability(facts(device: .limited("relay"))) == .hidden(.limitedDevice))
    }

    @Test func thisMacsDeviceIsReadFromItsOwnRow() {
        func row(_ id: String, scope: String?, via: String? = "listener", revoked: Bool = false) -> WsModel.Device {
            WsModel.Device(id: 1, deviceID: id, userID: 1, userName: "cooper", name: "Mac", platform: "macOS",
                           appVersion: "1", createdAt: 0, revoked: revoked, pairedVia: via, scope: scope)
        }
        let other = String(repeating: "cd", count: 32)
        typealias T = DevicePairingApproval.ThisDevice
        #expect(T(devices: nil, deviceID: Self.macDeviceID) == .unknown)
        #expect(T(devices: [row(other, scope: nil)], deviceID: Self.macDeviceID) == .unknown)
        #expect(T(devices: [row(Self.macDeviceID.uppercased(), scope: nil)], deviceID: Self.macDeviceID) == .full)
        #expect(T(devices: [row(Self.macDeviceID, scope: "destructive")], deviceID: Self.macDeviceID) == .full)
        #expect(T(devices: [row(Self.macDeviceID, scope: "write")], deviceID: Self.macDeviceID) == .limited("write"))
        #expect(T(devices: [row(Self.macDeviceID, scope: nil, via: "relay")], deviceID: Self.macDeviceID) == .limited("relay"))
        #expect(T(devices: [row(Self.macDeviceID, scope: nil, revoked: true)], deviceID: Self.macDeviceID) == .unknown)
    }

    // MARK: The request list

    static func pendingRequest(scope: String? = nil, via: String? = "listener", key: Bool = true)
        -> Ws.Device.Pairing.Pending.Response.Request
    {
        .init(requestID: "r1", name: "MacBook Air", platform: "macOS", appVersion: "0.8.0", sourceIP: "10.0.0.20",
              deviceID: String(repeating: "EF", count: 32), codeChoices: ["418 207", "111111", "222222"],
              approvalKeyPresent: key, via: via, requestedScope: scope, createdAt: 1, expiresAt: 601)
    }

    @Test func requestsStateTheBoundaryBeforeApproval() {
        let full = DevicePairingApproval.Request(Self.pendingRequest())
        #expect(full.fingerprint == String(repeating: "ef", count: 32))
        #expect(full.codeChoices == ["418207", "111111", "222222"])
        #expect(full.access == .full && full.access.approvedScope == nil)
        #expect(full.access.title == "Full device")
        let text = full.boundary(account: "cooper", node: "nas")
        #expect(text.contains("“MacBook Air” will act as cooper on nas, with cooper's permissions"))
        #expect(text.contains("a full device"))
        #expect(text.contains("brings its own approval key"))

        let scoped = DevicePairingApproval.Request(Self.pendingRequest(scope: "read", key: false))
        #expect(scoped.access == .scoped(.read) && scoped.access.approvedScope == .read)
        #expect(scoped.access.title.hasPrefix("Scoped device"))
        #expect(scoped.boundary(account: "cooper", node: "nas").contains("held to read only"))
        #expect(scoped.boundary(account: "cooper", node: "nas").contains("brings no approval key"))

        // A request asking for everything is a full device; one through the relay is read-only whatever it asks.
        #expect(DevicePairingApproval.Request(Self.pendingRequest(scope: "destructive")).access == .full)
        let relayed = DevicePairingApproval.Request(Self.pendingRequest(scope: "destructive", via: "relay"))
        #expect(relayed.access == .relayReadOnly && relayed.access.approvedScope == nil)
        #expect(relayed.boundary(account: "cooper", node: "nas").contains("read only because it asks through Vaulthalla Cloud"))
    }

    @Test func theWindowSaysWhatToTypeOnTheOtherDevice() throws {
        typealias R = Ws.Device.Pairing.Open.Response
        let pin = String(repeating: "12", count: 32)
        let answer = R(window: .init(ownerID: 1, openedAt: 1_000, expiresAt: 1_600), serverTime: 1_000, port: 36972,
                       remote: true, nodeID: "node-1", serverSpkiSha256: pin,
                       endpoints: .init(port: 36972, remote: true, listening: true, generatedAt: 1_000, candidates: [
                           .init(host: "127.0.0.1", port: 36972, kind: "loopback", source: "interface"),
                           .init(host: "10.0.0.11", port: 36972, kind: "lan", source: "interface"),
                           .init(host: "fd00::11", port: 36972, kind: "lan", source: "interface"),
                           .init(host: "10.0.0.11", port: 36972, kind: "lan", source: "mdns"),
                       ]))
        let window = DevicePairingApproval.Window(answer, receivedAt: Date(timeIntervalSince1970: 900))
        #expect(window.addresses == ["10.0.0.11:36972", "[fd00::11]:36972"])
        #expect(window.skew == 100)
        #expect(window.remaining(at: Date(timeIntervalSince1970: 900)) == 600)
        #expect(window.isExpired(at: Date(timeIntervalSince1970: 1_500)))
        let link = try PairLink(string: try #require(window.link))
        #expect(link.nodeID == "node-1")
        #expect(link.serverSPKISHA256 == Hex.decode(pin, length: 32))
        #expect(link.endpoints.map(\.description) == window.addresses)

        // An older node says neither key nor endpoints: no link, and only the port to give.
        let old = DevicePairingApproval.Window(R(window: .init(ownerID: 1, openedAt: 0, expiresAt: 600), serverTime: 0,
                                                 port: 36972, remote: false), receivedAt: Date(timeIntervalSince1970: 0))
        #expect(old.link == nil && old.addresses.isEmpty && !old.remote)
    }

    // MARK: Approve and decline

    private func waitFor(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw TestFailure("condition not met") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func sheet(_ node: FakePairingNode, signer: (any ApprovalSigner)?) -> PairAnotherDevice {
        PairAnotherDevice(nodeName: "nas", transport: node.session, context: node.approvalContext,
                          interval: .milliseconds(20)) { signer }
    }

    @Test func approvesWithThePickedCodeAndThisMacsApprovalKey() async throws {
        let node = FakePairingNode(macDeviceID: Self.macDeviceID)
        let model = sheet(node, signer: node.approvalKey)
        model.start()
        try await waitFor { if case .open = model.state { true } else { false } }
        #expect(model.requests.isEmpty)

        node.addRequest(deviceID: String(repeating: "cd", count: 32), name: "MacBook Air", code: "418207", scope: nil)
        try await waitFor { model.requests.count == 1 }
        let request = try #require(model.requests.first)
        #expect(request.codeChoices.contains("418207"))

        await model.approve(request, code: "418207")
        guard case .paired(let device)? = model.decision else { throw TestFailure("expected paired, got \(String(describing: model.decision))") }
        #expect(device.deviceID == String(repeating: "cd", count: 32))
        #expect(model.state == .closed && model.requests.isEmpty && model.problem == nil)
        // One approval key signature for exactly this request's target; no scope sent for a full device.
        #expect(node.session.count(of: "device.approval.submit") == 1)
        #expect(node.session.payloads(of: "device.pairing.approve").last?["scope"] == nil)
        #expect(node.session.payloads(of: "device.pairing.approve").last?["code"]?.stringValue == "418207")
    }

    @Test func aScopedRequestIsApprovedWithExactlyTheScopeShown() async throws {
        let node = FakePairingNode(macDeviceID: Self.macDeviceID)
        node.set { $0.scopes = true }
        let model = sheet(node, signer: node.approvalKey)
        model.start()
        node.addRequest(deviceID: String(repeating: "cd", count: 32), name: "Agent", code: "123456", scope: .read)
        try await waitFor { model.requests.count == 1 }
        let request = try #require(model.requests.first)
        #expect(request.access == .scoped(.read))
        await model.approve(request, code: "123456")
        #expect(node.session.payloads(of: "device.pairing.approve").last?["scope"]?.stringValue == "read")
        #expect(node.snapshot.deviceScopes[String(repeating: "cd", count: 32)] == "read")
        #expect(model.isPaired)
    }

    @Test func aWrongCodeDeclinesAndACodeOutsideTheChoicesIsNeverSent() async throws {
        let node = FakePairingNode(macDeviceID: Self.macDeviceID)
        let model = sheet(node, signer: node.approvalKey)
        model.start()
        node.addRequest(deviceID: String(repeating: "cd", count: 32), name: "MacBook Air", code: "418207", scope: nil)
        try await waitFor { model.requests.count == 1 }
        let request = try #require(model.requests.first)

        await model.approve(request, code: "999999")
        #expect(model.problem == DevicePairingApproval.Failure.notAChoice.description)
        #expect(node.session.count(of: "device.pairing.approve") == 0)

        await model.approve(request, code: "111111")
        #expect(model.decision == .wrongCode(name: "MacBook Air"))
        #expect(model.requests.isEmpty)
        #expect(node.snapshot.requests.first?.state == "denied")
        if case .open = model.state {} else { Issue.record("the window stays open after a wrong code") }
        await model.close()
    }

    @Test func declineTellsTheNode() async throws {
        let node = FakePairingNode(macDeviceID: Self.macDeviceID)
        let model = sheet(node, signer: node.approvalKey)
        model.start()
        node.addRequest(deviceID: String(repeating: "cd", count: 32), name: "MacBook Air", code: "418207", scope: nil)
        try await waitFor { model.requests.count == 1 }
        await model.deny(try #require(model.requests.first))
        #expect(model.decision == .declined(name: "MacBook Air"))
        #expect(node.snapshot.requests.first?.state == "denied")
        #expect(node.session.count(of: "device.pairing.approve") == 0)
        await model.close()
        #expect(node.session.count(of: "device.pairing.close") == 1)
        #expect(!node.snapshot.window)
    }

    @Test func withoutAnApprovalKeyNothingIsApprovedAndItSaysWhy() async throws {
        let node = FakePairingNode(macDeviceID: Self.macDeviceID)
        node.set { $0.consoleOnly = true }
        let model = sheet(node, signer: node.approvalKey)
        model.start()
        node.addRequest(deviceID: String(repeating: "cd", count: 32), name: "MacBook Air", code: "418207", scope: nil)
        try await waitFor { model.requests.count == 1 }
        await model.approve(try #require(model.requests.first), code: "418207")
        #expect(model.decision == nil)
        #expect(model.problem?.contains("approval key on nas") == true)
        #expect(node.snapshot.requests.first?.state == "pending")

        // No key on this Mac at all: the same, and nothing is signed.
        let keyless = FakePairingNode(macDeviceID: Self.macDeviceID)
        let other = sheet(keyless, signer: nil)
        other.start()
        keyless.addRequest(deviceID: String(repeating: "cd", count: 32), name: "Air", code: "418207", scope: nil)
        try await waitFor { other.requests.count == 1 }
        await other.approve(try #require(other.requests.first), code: "418207")
        #expect(other.problem?.contains("approval key") == true)
        #expect(keyless.session.count(of: "device.approval.challenge") == 0)
        await model.close()
        await other.close()
    }

    @Test func anotherUsersWindowAndARefusalAreShownInTheNodesWords() async throws {
        let busy = ScriptedNode()
        busy.answer("device.pairing.open") { _ in .refuse("cooper's pairing window is open", code: "conflict") }
        let model = PairAnotherDevice(nodeName: "nas", transport: busy, context: nil) { nil }
        model.start()
        try await waitFor { model.state != .opening }
        #expect(model.state == .busy("cooper's pairing window is open"))
        await model.close()
        #expect(busy.count(of: "device.pairing.close") == 0)

        let denied = ScriptedNode()
        denied.answer("device.pairing.open") { _ in .refuse("this account cannot pair devices", code: "denied") }
        let refused = PairAnotherDevice(nodeName: "nas", transport: denied, context: nil) { nil }
        refused.start()
        try await waitFor { refused.state != .opening }
        #expect(refused.state == .failed("this account cannot pair devices"))
    }

    @Test func aWindowClosedElsewhereEndsTheWait() async throws {
        let node = FakePairingNode(macDeviceID: Self.macDeviceID)
        let model = sheet(node, signer: node.approvalKey)
        model.start()
        try await waitFor { if case .open = model.state { true } else { false } }
        node.set { $0.window = false }
        try await waitFor { model.state == .closed }
        await model.close()
        #expect(node.session.count(of: "device.pairing.close") == 0)
    }

    // MARK: Touch ID, Apple Watch, password

    @Test func newApprovalKeysAllowTouchIDTheWatchOrThePassword() throws {
        let flags = try #require(ApprovalKeyPrompt.touchIDWatchOrPassword.accessFlags)
        #expect(flags.contains(.privateKeyUsage))
        #expect(flags.contains(.biometryAny) && flags.contains(.companion) && flags.contains(.devicePasscode))
        #expect(flags.contains(.or) && !flags.contains(.and))
        #expect(!flags.contains(.userPresence))
        #expect(ApprovalKeyPrompt.touchIDWatchOrPassword.allowsWatch)
        #expect(ApprovalKeyPrompt.touchIDWatchOrPassword.asked.contains("Apple Watch"))
        // Keys made before keep their access control, and say so.
        #expect(ApprovalKeyPrompt.touchIDOrPassword.accessFlags == [.privateKeyUsage, .userPresence])
        #expect(!ApprovalKeyPrompt.touchIDOrPassword.allowsWatch)
        #expect(!ApprovalKeyPrompt.touchIDOrPassword.asked.contains("Watch"))
        #expect(ApprovalKeyPrompt.none.accessFlags == nil)
        // The flags make a valid access control (no key is made: that needs a signed process).
        var error: Unmanaged<CFError>?
        #expect(SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) != nil)
    }

    @Test func replacingTheKeyKeepsTheOldOneUnlessTheNodeTakesTheNew() async throws {
        let newKey = SoftwareApprovalKey()
        let stored = Shared<[ApprovalKeyPrompt]>([])
        let save: (Data, ApprovalKeyPrompt) throws -> Void = { _, prompt in stored.value.append(prompt) }

        // Today's node: one key per device, so the new one is refused and nothing is stored.
        let today = ScriptedNode()
        today.answer("device.approval.key.register") { _ in .refuse("this device already has an approval key", code: "conflict") }
        let refused = try await ApprovalKeyReplacement.start(newKey, stored: Data([1]), prompt: .touchIDWatchOrPassword,
                                                             via: today, store: save)
        #expect(refused == .nodeCannotReplace("this device already has an approval key"))
        #expect(stored.value.isEmpty)
        #expect(today.payloads(of: "device.approval.key.register").first?["public_key_spki_b64"]?.stringValue
            == newKey.publicKeySPKI.base64EncodedString())

        // A node that takes it after a console approval: stored only once registered.
        let later = ScriptedNode()
        let approved = Shared(false)
        later.answer("device.approval.key.register") { _ in
            approved.value ? .ok(["registered": true])
                : .fail(.stepUpRequired(WsStepUp(family: "device.trust", target: "device.approval.key.register:7:ab",
                                                 methods: ["console_approval"]), message: "approve"))
        }
        let approval: JSONValue = ["approval_id": "a1", "state": "pending", "family": "device.trust",
                                   "target": "device.approval.key.register:7:ab", "summary": "Replace",
                                   "device": ["id": 7, "device_id": .string(Self.macDeviceID), "name": "Mac"],
                                   "created_at": 1, "expires_at": 301]
        later.answer("device.approval.request") { _ in .ok(approval) }
        later.answer("device.approval.status") { _ in
            guard case .object(var object) = approval else { return .ok(approval) }
            object["state"] = approved.value ? "approved" : "pending"
            return .ok(.object(object))
        }
        let waiting = try await ApprovalKeyReplacement.start(newKey, stored: Data([1]), prompt: .touchIDWatchOrPassword,
                                                             via: later, store: save)
        #expect(waiting == .waitingForConsole(approvalID: "a1"))
        #expect(stored.value.isEmpty)
        #expect(later.payloads(of: "device.approval.request").first?["summary"]?.stringValue?.contains("Apple Watch") == true)
        let still = try await ApprovalKeyReplacement.finish("a1", key: newKey, stored: Data([1]),
                                                            prompt: .touchIDWatchOrPassword, via: later, store: save)
        #expect(still == .waitingForConsole(approvalID: "a1") && stored.value.isEmpty)
        approved.value = true
        let done = try await ApprovalKeyReplacement.finish("a1", key: newKey, stored: Data([1]),
                                                           prompt: .touchIDWatchOrPassword, via: later, store: save)
        #expect(done == .replaced)
        #expect(stored.value == [.touchIDWatchOrPassword])
    }
}
