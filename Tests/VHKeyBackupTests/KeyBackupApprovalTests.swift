import CryptoKit
import Foundation
import LocalAuthentication
import Synchronization
import Testing
import VHContract
import VHCore
import VHKeyBackup
import VHNodes
import VHOnePassword
import VHTransport

/// A backup run's one approval (server ops/BackupGrants.cpp; Desktop key backup, 2026-12-02): before a node's exports
/// the run reads this Mac's key-backup grant and, when vaults it is about to export aren't covered, makes one
/// request covering them all, answered by this Mac's approval key. No prompt when nothing new needs covering.
///
/// Worth (every test here, all in memory through fake node transports and a software signer): catches a backup run
/// that prompts more than once, sends a grant request it didn't need, exports a vault the grant doesn't cover, or
/// reports a cancel, a lost key or a refusal as something else.
@Suite struct KeyBackupApprovalTests {
    static let context = ApprovalContext(nodeID: "node-1", serverSPKISHA256: Data(repeating: 0xA1, count: 32),
                                         deviceSPKISHA256: Data(repeating: 0xB2, count: 32))

    static func target(node: GrantNode) -> KeyBackupNode {
        KeyBackupNode(id: NodeID(rawValue: "n1"), backupID: "node-1", name: "Home lab", transport: node)
    }

    /// Approvals backed by `signer`, or none until `register` stores one (what the app's ApprovalKeys does).
    static func approvals(_ signer: (any ApprovalSigner)?, node: GrantNode) -> (KeyBackupApprovals, Counter) {
        let key = Mutex<(any ApprovalSigner)?>(signer)
        let registrations = Counter()
        let approvals = KeyBackupApprovals(
            key: { _ in key.withLock { $0 }.map { .ready(signer: $0, context: context) } ?? .none },
            register: { _ in
                registrations.add()
                let new = SoftwareApprovalKey()
                guard node.register(new) else { return .consoleApprovalNeeded }
                key.withLock { $0 = new }
                return .registered
            })
        return (approvals, registrations)
    }

    static func row(_ vault: Int64, status: BackupStatus = .needsBackup(.neverBackedUp)) -> VaultKeyRow {
        VaultKeyRow(nodeID: NodeID(rawValue: "n1"), nodeName: "Home lab", backupNodeID: "node-1", vaultID: vault,
                    vaultName: "Vault \(vault)", deleted: false,
                    daemon: DaemonKeyStatus(vaultUUID: String(vault), version: 1, keyCheck: "kc"), item: nil,
                    status: status, onePasswordChecked: true)
    }

    static let sync = KeyBackupSync(store: RefusingStore(), settings: OnePasswordSettings(account: "test"))
    static let vault = OnePasswordVault(id: "op", title: "Vaulthalla", created: false)

    // MARK: One request covering the run

    @Test func noGrantIsOneCreateCoveringEveryVaultWithOnePrompt() async {
        let node = GrantNode(context: Self.context)
        let signer = CountingSigner()
        node.register(signer)
        let (approvals, registrations) = Self.approvals(signer, node: node)
        var asked: [Int] = []
        let coverage = await Self.sync.cover([3, 1, 2], on: Self.target(node: node), approvals: approvals) { asked.append($0) }
        #expect(coverage == .ready(grants: true))
        #expect(node.commands == ["device.backup.grant.list", "device.backup.grant.create", "device.approval.challenge",
                                  "device.approval.submit", "device.backup.grant.create"])
        #expect(node.payloads(of: "device.backup.grant.create").allSatisfy { $0 == ["vault_ids": [1, 2, 3]] })
        #expect(signer.count == 1 && asked == [3] && registrations.value == 0)
        #expect(node.grant?.vaultIDs == [1, 2, 3])
    }

    @Test func aPartialGrantIsOneExtendWithOnlyTheMissingVaults() async {
        let node = GrantNode(context: Self.context)
        node.seed(vaults: [1, 2], origin: "migrated")
        let signer = CountingSigner()
        node.register(signer)
        let (approvals, _) = Self.approvals(signer, node: node)
        var asked: [Int] = []
        let coverage = await Self.sync.cover(Array(1...31), on: Self.target(node: node), approvals: approvals) { asked.append($0) }
        #expect(coverage == .ready(grants: true))
        #expect(node.commands == ["device.backup.grant.list", "device.backup.grant.extend", "device.approval.challenge",
                                  "device.approval.submit", "device.backup.grant.extend"])
        let sent = node.payloads(of: "device.backup.grant.extend")
        #expect(sent.allSatisfy { $0 == ["grant_id": 9, "vault_ids": .array((Int64(3)...31).map { .integer($0) })] })
        #expect(signer.count == 1 && asked == [29])
        #expect(node.grant?.vaultIDs == Array(1...31))
    }

    @Test func aGrantThatCoversTheRunAsksForNothing() async {
        let node = GrantNode(context: Self.context)
        node.seed(vaults: [1, 2, 3])
        let signer = CountingSigner()
        node.register(signer)
        let (approvals, registrations) = Self.approvals(signer, node: node)
        var asked = 0
        let coverage = await Self.sync.cover([2, 3], on: Self.target(node: node), approvals: approvals) { _ in asked += 1 }
        #expect(coverage == .ready(grants: true))
        #expect(node.commands == ["device.backup.grant.list"])
        #expect(signer.count == 0 && asked == 0 && registrations.value == 0)
        // Nothing to export: not even the grant is read.
        #expect(await Self.sync.cover([], on: Self.target(node: node), approvals: approvals) == .ready(grants: true))
        #expect(node.commands == ["device.backup.grant.list"])
    }

    @Test func aRevokedGrantIsReplacedByOneCreate() async {
        let node = GrantNode(context: Self.context)
        node.seed(vaults: [1, 2], revoked: true)
        let signer = CountingSigner()
        node.register(signer)
        let (approvals, _) = Self.approvals(signer, node: node)
        #expect(await Self.sync.cover([1, 2, 5], on: Self.target(node: node), approvals: approvals) == .ready(grants: true))
        #expect(node.count(of: "device.backup.grant.create") == 2 && node.count(of: "device.backup.grant.extend") == 0)
        #expect(signer.count == 1)
    }

    @Test func aPausedGrantIsConfirmedAndExtended() async {
        let node = GrantNode(context: Self.context)
        node.seed(vaults: [1], suspended: true)
        let signer = CountingSigner()
        node.register(signer)
        let (approvals, _) = Self.approvals(signer, node: node)
        #expect(await Self.sync.cover([1, 2], on: Self.target(node: node), approvals: approvals) == .ready(grants: true))
        #expect(node.count(of: "device.backup.grant.confirm") == 2 && node.count(of: "device.backup.grant.extend") == 2)
        // Two targets: the node takes no single approval for both.
        #expect(signer.count == 2)
        #expect(node.grant?.vaultIDs == [1, 2] && node.grant?.suspendedAt == nil)
    }

    // MARK: No approval key here

    @Test func aMacWithoutAnApprovalKeyRegistersOneInlineAndContinues() async {
        let node = GrantNode(context: Self.context)
        let (approvals, registrations) = Self.approvals(nil, node: node)
        #expect(await Self.sync.cover([1, 2], on: Self.target(node: node), approvals: approvals) == .ready(grants: true))
        #expect(registrations.value == 1)
        #expect(node.grant?.vaultIDs == [1, 2])
    }

    @Test func aNodeThatWantsItsConsoleForTheKeyStopsWithOneClearSentence() async {
        let node = GrantNode(context: Self.context)
        node.consoleForRegistration = true
        let (approvals, registrations) = Self.approvals(nil, node: node)
        let coverage = await Self.sync.cover([1, 2], on: Self.target(node: node), approvals: approvals)
        #expect(coverage == .blocked(KeyBackupGrantCopy.approvalKeyNeeded(node: "Home lab")))
        #expect(registrations.value == 1)
        #expect(node.commands == ["device.backup.grant.list"], "no grant request without a key to answer it")
        let words = KeyBackupGrantCopy.approvalKeyNeeded(node: "Home lab")
        #expect(words.contains("update Vaulthalla on Home lab"))
        #expect(words.contains("\(ApprovalKeySetup.action) on its Devices › This Mac"))
        #expect(!words.contains("approve it on this device"))

        // In a run: every vault that would export fails with that sentence, none is exported.
        let outcomes = await KeyBackupSync(store: RefusingStore(), settings: OnePasswordSettings(account: "test"),
                                           approvals: approvals)
            .run([Self.row(1), Self.row(2)], nodes: [Self.target(node: node)], into: Self.vault)
        #expect(outcomes.count == 2)
        #expect(outcomes.values.allSatisfy { $0 == .failed(step: .approve, message: words) })
        #expect(node.count(of: "vault.keys.export") == 0)
    }

    @Test func aKeyTheNodeLostIsSetUpAgainOnce() async {
        let node = GrantNode(context: Self.context)
        // This Mac holds a key the node never took.
        let (approvals, registrations) = Self.approvals(CountingSigner(), node: node)
        #expect(await Self.sync.cover([4], on: Self.target(node: node), approvals: approvals) == .ready(grants: true))
        #expect(registrations.value == 1)
        #expect(node.grant?.vaultIDs == [4])
    }

    // MARK: Cancelling, and a step-up on an export

    @Test func aSignatureThatFailsIsSaidAsAFailureNotACancel() async {
        let node = GrantNode(context: Self.context)
        let signer = FailingSigner()
        node.register(signer)
        let (approvals, _) = Self.approvals(signer, node: node)
        #expect(await Self.sync.cover([1, 2], on: Self.target(node: node), approvals: approvals)
            == .blocked(KeyBackupGrantCopy.couldNotSign(node: "Home lab")))
        #expect(node.count(of: "device.approval.submit") == 0 && node.grant == nil)
    }

    @Test func cancellingThePromptEndsTheNodeWithNothingSent() async {
        let node = GrantNode(context: Self.context)
        let signer = CancellingSigner()
        node.register(signer)
        let (approvals, _) = Self.approvals(signer, node: node)
        #expect(await Self.sync.cover([1, 2], on: Self.target(node: node), approvals: approvals) == .cancelled)
        #expect(node.count(of: "device.approval.submit") == 0 && node.grant == nil)

        let recorder = Mutex<[String]>([])
        let outcomes = await KeyBackupSync(store: RefusingStore(), settings: OnePasswordSettings(account: "test"),
                                           approvals: approvals)
            .run([Self.row(1), Self.row(2), Self.row(3, status: .mismatch(.wrongItem))], nodes: [Self.target(node: node)],
                 into: Self.vault) { event in
                switch event {
                case .approving(let name, let vaults): recorder.withLock { $0.append("approving \(name) \(vaults)") }
                case .started(let id): recorder.withLock { $0.append("started \(id)") }
                case .finished: break
                }
            }
        let events = recorder.withLock { $0 }
        #expect(events.first == "approving Home lab 2", "asked before any vault starts")
        #expect(outcomes.values.allSatisfy { $0 == .skipped(KeyBackupWords.cancelled) })
        #expect(node.count(of: "vault.keys.export") == 0)
    }

    @Test func aStepUpOnAnExportIsReportedPerVaultWithoutAnotherPrompt() async {
        let node = GrantNode(context: Self.context)
        node.seed(vaults: [1, 2])
        node.exportsAskForApproval = true
        let signer = CountingSigner()
        node.register(signer)
        let (approvals, _) = Self.approvals(signer, node: node)
        let outcomes = await KeyBackupSync(store: RefusingStore(), settings: OnePasswordSettings(account: "test"),
                                           approvals: approvals)
            .run([Self.row(1), Self.row(2)], nodes: [Self.target(node: node)], into: Self.vault)
        let words = KeyBackupWords.export(.stepUpRequired(WsStepUp(family: "keys", target: "x", methods: []),
                                                          message: "raw"), node: "Home lab")
        #expect(outcomes.values.allSatisfy { $0 == .failed(step: .export, message: words) })
        #expect(words.hasPrefix("Home lab asked for an approval for this vault’s key"))
        #expect(!words.contains("raw"))
        #expect(node.count(of: "vault.keys.export") == 2)
        #expect(node.count(of: "device.approval.challenge") == 0 && signer.count == 0)
    }

    @Test func onlyVaultsThatExportNeedCovering() {
        #expect(KeyBackupSync.exports(Self.row(1), force: false))
        #expect(KeyBackupSync.exports(Self.row(1, status: .rotating(missingVersions: [2])), force: false))
        #expect(!KeyBackupSync.exports(Self.row(1, status: .rotating(missingVersions: [])), force: false))
        #expect(!KeyBackupSync.exports(Self.row(1, status: .backedUp(confirmed: true)), force: false))
        #expect(KeyBackupSync.exports(Self.row(1, status: .backedUp(confirmed: true)), force: true))
        #expect(!KeyBackupSync.exports(Self.row(1, status: .mismatch(.wrongItem)), force: true))
        #expect(!KeyBackupSync.exports(Self.row(1, status: .unknown), force: false))
    }
}

// MARK: - Fakes

final class Counter: Sendable {
    private let storage = Mutex(0)
    func add() { storage.withLock { $0 += 1 } }
    var value: Int { storage.withLock { $0 } }
}

/// A software approval key that counts its prompts.
final class CountingSigner: ApprovalSigner {
    let key = SoftwareApprovalKey()
    private let prompts = Counter()
    var count: Int { prompts.value }
    var publicKeySPKI: Data { key.publicKeySPKI }
    func sign(_ payload: Data) throws -> Data {
        prompts.add()
        return try key.sign(payload)
    }
}

/// The person cancels the prompt: what a dismissed Touch ID sheet raises.
struct CancellingSigner: ApprovalSigner {
    let publicKeySPKI = SoftwareApprovalKey().publicKeySPKI
    func sign(_ payload: Data) throws -> Data { throw LAError(.userCancel) }
}

/// The key fails to sign for a reason that isn't the person's choice.
struct FailingSigner: ApprovalSigner {
    struct Broken: Error {}
    let publicKeySPKI = SoftwareApprovalKey().publicKeySPKI
    func sign(_ payload: Data) throws -> Data { throw Broken() }
}

/// 1Password, never reached by these tests.
struct RefusingStore: KeyBackupStore {
    struct Unexpected: Error {}
    func checkAccount(_ account: String) async throws -> OnePasswordAccountStatus { throw Unexpected() }
    func ensureVault(title: String) async throws -> OnePasswordVault { throw Unexpected() }
    func listItems(onePasswordVaultID: String) async throws -> [BackupItem] { throw Unexpected() }
    func upsert(_ backup: BackupUpsert) async throws -> BackupUpsertOutcome { throw Unexpected() }
    func reveal(onePasswordVaultID: String, itemID: String, versions: [Int]?) async throws -> RevealedKeys {
        throw Unexpected()
    }
    func attest(_ update: AttestationUpdate) async throws -> AttestationUpdateOutcome { throw Unexpected() }
}

/// A node with this Mac's key-backup grant, as ops/BackupGrants.cpp keeps it: create, extend and confirm need a
/// `device.trust` approval for exactly their target, answered by a registered approval key's signature over the
/// canonical payload (single use); `vault.keys.export` outside the grant asks for an approval.
final class GrantNode: NodeTransport {
    struct State {
        var grant: WsModel.KeyBackupGrant?
        var sent: [(command: String, payload: JSONValue)] = []
        var key: P256.Signing.PublicKey?
        var approved: String?
        var challenge: (target: String, payload: Data)?
    }

    let context: ApprovalContext
    let deviceRow = 7
    let state = Mutex(State())
    /// The node wants its web console for a first approval key (today's server).
    var consoleForRegistration: Bool {
        get { flags.withLock { $0.console } }
        set { flags.withLock { $0.console = newValue } }
    }
    /// Exports ask for an approval even when the grant names the vault (a race, an older node).
    var exportsAskForApproval: Bool {
        get { flags.withLock { $0.exportStepUp } }
        set { flags.withLock { $0.exportStepUp = newValue } }
    }
    private let flags = Mutex((console: false, exportStepUp: false))

    init(context: ApprovalContext) { self.context = context }

    var commands: [String] { state.withLock { $0.sent.map(\.command) } }
    func payloads(of command: String) -> [JSONValue] {
        state.withLock { $0.sent.filter { $0.command == command }.map(\.payload) }
    }
    func count(of command: String) -> Int { payloads(of: command).count }
    var grant: WsModel.KeyBackupGrant? { state.withLock { $0.grant } }

    /// Registers `signer`'s key as this Mac's approval key here; false when the node wants its console for it.
    @discardableResult
    func register(_ signer: any ApprovalSigner) -> Bool {
        guard !consoleForRegistration else { return false }
        let key = try? P256.Signing.PublicKey(derRepresentation: signer.publicKeySPKI)
        state.withLock { $0.key = key }
        return true
    }

    func seed(vaults: [Int64], origin: String = "approved", suspended: Bool = false, revoked: Bool = false) {
        state.withLock {
            $0.grant = WsModel.KeyBackupGrant(
                id: 9, deviceID: "ab", deviceName: "Mac", origin: origin, approvedVia: nil, vaultIDs: vaults,
                createdAt: 1, confirmedAt: nil, lastUsedAt: nil, suspendedAt: suspended ? 2 : nil,
                revokedAt: revoked ? 3 : nil, revokedReason: revoked ? "manual" : nil, active: !suspended && !revoked)
        }
    }

    func send<R: WsRequest>(_ request: R.Type, payload: R.Payload) async throws(WsError) -> R.Response {
        let command = R.command.rawValue
        let json: JSONValue
        do {
            json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(payload))
        } catch {
            throw .error("payload didn't encode")
        }
        state.withLock { $0.sent.append((command, json)) }
        let answer: any Encodable = try respond(R.command, json)
        do {
            return try JSONDecoder().decode(R.Response.self, from: JSONEncoder().encode(answer))
        } catch {
            throw .contractMismatch("\(command): \(error)")
        }
    }

    func sendSensitive(_ command: WsCommand, payload: SecretBytes) async throws(WsError) -> SecretBytes {
        state.withLock { $0.sent.append((command.rawValue, .null)) }
        if exportsAskForApproval {
            throw .stepUpRequired(WsStepUp(family: "keys", target: "vault.keys.export:1", methods: ["device_approval"]),
                                  message: "This needs a person's approval")
        }
        throw .error("not scripted")
    }

    private func ids(_ json: JSONValue) -> [Int64] {
        guard case .array(let items)? = json["vault_ids"] else { return [] }
        return Array(Set(items.compactMap { if case .integer(let n) = $0 { n } else { nil } })).sorted()
    }

    private func grantID(_ json: JSONValue) -> Int64? {
        if case .integer(let n)? = json["grant_id"] { return n }
        return nil
    }

    /// The approval for `target`, used up; else the step-up a request without one gets.
    private func require(_ target: String) throws(WsError) {
        let (approved, hasKey) = state.withLock { state -> (Bool, Bool) in
            defer { if state.approved == target { state.approved = nil } }
            return (state.approved == target, state.key != nil)
        }
        guard !approved else { return }
        throw .stepUpRequired(WsStepUp(family: "device.trust", target: target,
                                       methods: hasKey ? ["device_approval", "console_approval"] : ["console_approval"]),
                              message: "This needs a person's approval: approve it on this device or in the web console")
    }

    private func respond(_ command: WsCommand, _ json: JSONValue) throws(WsError) -> any Encodable {
        let list = { (ids: [Int64]) in ids.map(String.init).joined(separator: ",") }
        switch command {
        case .deviceBackupGrantList:
            return Ws.Device.Backup.Grant.List.Response(grants: state.withLock { $0.grant.map { [$0] } ?? [] })
        case .deviceBackupGrantCreate:
            let vaults = ids(json)
            if state.withLock({ $0.grant.map { $0.revokedAt == nil } ?? false }) { throw .conflict("extend it instead") }
            try require("device.backup.grant.create:\(deviceRow):\(list(vaults))")
            seed(vaults: vaults)
            return Ws.Device.Backup.Grant.Create.Response(grant: grant!)
        case .deviceBackupGrantExtend:
            let vaults = ids(json)
            guard let id = grantID(json), id == grant?.id else { throw .notFound("no grant") }
            try require("device.backup.grant.extend:\(id):\(list(vaults))")
            state.withLock { state in
                let merged = Array(Set((state.grant?.vaultIDs ?? []) + vaults)).sorted()
                state.grant?.vaultIDs = merged
            }
            return Ws.Device.Backup.Grant.Extend.Response(grant: grant!)
        case .deviceBackupGrantConfirm:
            guard let id = grantID(json), id == grant?.id else { throw .notFound("no grant") }
            try require("device.backup.grant.confirm:\(id)")
            state.withLock {
                $0.grant?.suspendedAt = nil
                $0.grant?.active = true
            }
            return Ws.Device.Backup.Grant.Confirm.Response(grant: grant!)
        case .deviceApprovalChallenge:
            guard state.withLock({ $0.key != nil }) else { throw .refused(code: "approval_key_unavailable", message: "no key") }
            guard case .string(let family)? = json["family"], case .string(let target)? = json["target"] else {
                throw .invalid("family and target")
            }
            let challenge = Data(repeating: 0x5C, count: 32)
            guard let payload = DeviceApproval.payload(context, challenge: challenge, family: family, target: target,
                                                       expiresAt: 1_900_000_000)
            else { throw .invalid("payload") }
            state.withLock { $0.challenge = (target, payload) }
            return Ws.Device.Approval.Challenge.Response(
                challengeID: "c1", challenge: String(repeating: "5c", count: 32),
                payloadB64: payload.base64EncodedString(), family: family, target: target, expiresAt: 1_900_000_000)
        case .deviceApprovalSubmit:
            guard case .string(let b64)? = json["signature_b64"], let der = Data(base64Encoded: b64),
                  let signature = try? P256.Signing.ECDSASignature(derRepresentation: der)
            else { throw .invalid("signature") }
            let ok = state.withLock { state -> String? in
                guard let key = state.key, let challenge = state.challenge,
                      key.isValidSignature(signature, for: challenge.payload)
                else { return nil }
                state.approved = challenge.target
                state.challenge = nil
                return challenge.target
            }
            guard let target = ok else { throw .invalid("bad signature") }
            return Ws.Device.Approval.Submit.Response(family: "device.trust", target: target, expiresAt: 1_900_000_300)
        default:
            throw .error("no answer scripted for \(command.rawValue)")
        }
    }
}
