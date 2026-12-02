import CryptoKit
import Foundation
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// This Mac's key-backup grants (server #362, desktop#48): the node's grant read into a state with plain words, the
/// grant chosen for this Mac out of the list, the Settings line, and revoking against a scripted node.
@Suite struct KeyBackupGrantsTests {
    static let now: Int64 = 1_795_000_000

    static func model(id: Int64 = 7, origin: String = "approved", via: String? = "device_approval",
                      vaults: [Int64] = [1, 2], confirmedAt: Int64? = nil, lastUsedAt: Int64? = now - 600,
                      suspendedAt: Int64? = nil, revokedAt: Int64? = nil, reason: String? = nil,
                      active: Bool? = nil) -> WsModel.KeyBackupGrant {
        WsModel.KeyBackupGrant(
            id: id, deviceID: "3ac2baf6", deviceName: "Studio Mac", origin: origin, approvedVia: via, vaultIDs: vaults,
            createdAt: now - 86_400 * 30, confirmedAt: confirmedAt, lastUsedAt: lastUsedAt, suspendedAt: suspendedAt,
            revokedAt: revokedAt, revokedReason: reason,
            active: active ?? (revokedAt == nil && suspendedAt == nil))
    }

    // MARK: State and origin

    @Test func theNodesFieldsBecomeOneState() {
        #expect(KeyBackupGrant(Self.model()).state == .active)
        #expect(KeyBackupGrant(Self.model(suspendedAt: Self.now - 60)).state
            == .suspended(since: Date(timeIntervalSince1970: TimeInterval(Self.now - 60))))
        // Revoked wins over suspended.
        let revoked = KeyBackupGrant(Self.model(suspendedAt: Self.now - 60, revokedAt: Self.now, reason: "recovery_code"))
        #expect(revoked.state == .revoked(at: Date(timeIntervalSince1970: TimeInterval(Self.now)), reason: .recoveryCodeSignIn))
        #expect(!revoked.isLive)
        // Live but not active for a reason this build can't tell: never shown as active.
        #expect(KeyBackupGrant(Self.model(active: false)).state == .inactive)
        // A reason from a newer daemon is kept.
        #expect(KeyBackupGrant(Self.model(revokedAt: Self.now, reason: "quantum_flux")).state
            == .revoked(at: Date(timeIntervalSince1970: TimeInterval(Self.now)), reason: .other("quantum_flux")))
    }

    @Test func whereTheGrantCameFromReadsPlainly() {
        #expect(KeyBackupGrant(Self.model()).origin == .approved(via: .thisMac))
        #expect(KeyBackupGrantCopy.origin(.approved(via: .thisMac)) == "Turned on from this Mac, approved with Touch ID")
        let migrated = KeyBackupGrant(Self.model(origin: "migrated", via: nil))
        #expect(migrated.isMigrated)
        #expect(KeyBackupGrantCopy.origin(migrated.origin) == "Carried over when Vaulthalla on the node was upgraded")
        #expect(KeyBackupGrant(Self.model(via: "webauthn")).origin == .approved(via: .passkey))
        #expect(KeyBackupGrant(Self.model(via: nil)).origin == .approved(via: nil))
        #expect(KeyBackupGrantCopy.origin(.other("imported")) == "Origin “imported”")
    }

    @Test func eachStateSaysWhatItMeansAndWhatBringsItBack() {
        #expect(KeyBackupGrantCopy.stateTitle(.active) == "Active")
        let paused = KeyBackupGrantCopy.stateDetail(.suspended(since: .now), node: "Home lab")
        #expect(paused.contains("More than 60 vault keys"))
        #expect(paused.hasSuffix("The next key backup from this Mac asks once on this Mac (Touch ID, your Apple Watch or your Mac’s password) and resumes it."))

        let recovery = KeyBackupGrantCopy.stateDetail(.revoked(at: .now, reason: .recoveryCodeSignIn), node: "Home lab")
        #expect(recovery.hasPrefix("Someone signed in to the account with a recovery code"))
        #expect(recovery.contains("nothing already stored in 1Password was touched"))
        #expect(recovery.hasSuffix("When the recovery cooldown is over, the next key backup from this Mac makes a new grant, with one approval on this Mac."))

        let turnedOff = KeyBackupGrantCopy.stateDetail(.revoked(at: .now, reason: .turnedOff), node: "Home lab")
        #expect(turnedOff.hasSuffix(" The next key backup from this Mac makes a new grant, with one approval on this Mac."))
        // Nothing sends people to the web console to turn key backup on any more.
        let everything = [KeyBackupGrantCopy.noGrant(node: "Home lab"), KeyBackupGrantCopy.migratedNote,
                          KeyBackupGrantCopy.revokeMessage(node: "Home lab", vaults: 2), paused, recovery, turnedOff]
            + [KeyBackupGrant.RevokeReason.deviceRevoked, .accountDeactivated, .exportPermissionLost, .deviceIdle]
            .map(KeyBackupGrantCopy.comesBack)
        for line in everything {
            #expect(!line.contains("web console"), "\(line)")
            #expect(!line.lowercased().contains("turn key backup on"), "\(line)")
        }
        #expect(KeyBackupGrantCopy.noGrant(node: "Home lab").hasPrefix("This Mac has no key-backup grant on Home lab yet. The next key backup from this Mac asks once on this Mac"))
        #expect(KeyBackupGrantCopy.revokedReason(.deviceIdle) == "This Mac hadn’t connected to the node for 90 days.")
        #expect(KeyBackupGrantCopy.revokedReason(.other(nil)) == "The grant ended.")
    }

    @Test func vaultsReadByNameOrId() {
        #expect(KeyBackupGrantCopy.vaults([1, 9], names: [1: "Photos"]) == ["Photos", "Vault 9"])
        #expect(KeyBackupGrantCopy.vaultCount(1) == "1 vault")
        #expect(KeyBackupGrantCopy.revokeMessage(node: "Home lab", vaults: 2).hasPrefix(
            "This Mac stops backing up the keys of 2 vaults on Home lab to 1Password. Nothing already stored in 1Password is touched."))
    }

    // MARK: Which grant is this Mac's

    @Test func theLiveGrantIsShownElseTheOneThatEndedLast() {
        let old = Self.model(id: 3, revokedAt: Self.now - 86_400, reason: "manual")
        let newer = Self.model(id: 4, revokedAt: Self.now - 60, reason: "recovery_code")
        let live = Self.model(id: 5)
        #expect(KeyBackupGrant.current(in: [old, live, newer])?.id == 5)
        #expect(KeyBackupGrant.current(in: [newer, old])?.id == 4)
        #expect(KeyBackupGrant.current(in: []) == nil)
    }

    @Test func theStatusTellsNoGrantFromAnOlderNodeAndFromNoAnswer() {
        let empty = Ws.Device.Backup.Grant.List.Response(grants: [])
        #expect(KeyBackupGrantStatus(empty, error: nil, support: .yes) == .none)
        #expect(KeyBackupGrantStatus(nil, error: nil, support: .no) == .unsupported)
        #expect(KeyBackupGrantStatus(nil, error: .unknownCommand("device.backup.grant.list"), support: .unknown)
            == .unsupported)
        #expect(KeyBackupGrantStatus(nil, error: .disconnected, support: .yes) == .unknown)
        let one = Ws.Device.Backup.Grant.List.Response(grants: [Self.model()])
        #expect(KeyBackupGrantStatus(one, error: nil, support: .unknown) == .grant(KeyBackupGrant(Self.model())))
    }

    // MARK: The Settings line

    @Test func theSettingsLineSumsUpEveryNode() {
        typealias E = KeyBackupGrantCopy.Entry
        let active = KeyBackupGrantStatus.grant(KeyBackupGrant(Self.model(vaults: [1, 2, 3])))
        let paused = KeyBackupGrantStatus.grant(KeyBackupGrant(Self.model(suspendedAt: Self.now)))
        let revoked = KeyBackupGrantStatus.grant(KeyBackupGrant(Self.model(revokedAt: Self.now, reason: "manual")))
        #expect(KeyBackupGrantCopy.summary([E(node: "Home lab", status: active),
                                            E(node: "Offsite", status: .grant(KeyBackupGrant(Self.model(vaults: [4, 5]))))])
            == "Backs up keys for 5 vaults on 2 nodes.")
        #expect(KeyBackupGrantCopy.summary([E(node: "Home lab", status: active), E(node: "Offsite", status: paused),
                                            E(node: "Studio", status: .unknown)])
            == "Backs up keys for 3 vaults on 1 node. Paused on Offsite. 1 node hasn’t answered.")
        #expect(KeyBackupGrantCopy.summary([E(node: "Home lab", status: revoked), E(node: "NAS", status: .none)])
            == "Backs up keys on no node without asking yet; the next backup asks once on this Mac. Revoked on Home lab.")
        #expect(KeyBackupGrantCopy.summary([E(node: "Home lab", status: .unknown)]) == "Not known yet: no node has answered.")
        #expect(KeyBackupGrantCopy.summary([]) == "No paired nodes.")
    }

    // MARK: What a backup run asks for

    @Test func aRunAsksForOneRequestCoveringWhatTheGrantLacks() {
        typealias R = KeyBackupGrantRequest
        #expect(R.covering([3, 1, 2, 1], grant: nil) == [.create(vaultIDs: [1, 2, 3])])
        #expect(R.covering([], grant: nil) == [])
        let revoked = KeyBackupGrant(Self.model(vaults: [1], revokedAt: Self.now, reason: "manual"))
        #expect(R.covering([1, 2], grant: revoked) == [.create(vaultIDs: [1, 2])])
        let partial = KeyBackupGrant(Self.model(origin: "migrated", via: nil, vaults: [1, 2]))
        #expect(R.covering(Array(1...31), grant: partial) == [.extend(grantID: 7, vaultIDs: Array(3...31))])
        #expect(R.covering([2, 1], grant: partial) == [])
        let paused = KeyBackupGrant(Self.model(vaults: [1, 2], suspendedAt: Self.now))
        #expect(R.covering([1], grant: paused) == [.confirm(grantID: 7)])
        #expect(R.covering([1, 5], grant: paused) == [.confirm(grantID: 7), .extend(grantID: 7, vaultIDs: [5])])
    }

    @Test func onlyTheTargetNamingExactlyTheRequestIsSigned() {
        let create = KeyBackupGrantRequest.create(vaultIDs: [2, 1, 3])
        #expect(create.accepts("device.backup.grant.create:7:1,2,3"))
        #expect(!create.accepts("device.backup.grant.create:7:1,2,3,4"))
        #expect(!create.accepts("device.backup.grant.create:7:1,2"))
        #expect(!create.accepts("device.backup.grant.create:0:1,2,3"))
        #expect(!create.accepts("device.backup.grant.create:07:1,2,3"))
        #expect(!create.accepts("device.backup.grant.create:x:1,2,3"))
        #expect(!create.accepts("device.backup.grant.extend:7:1,2,3"))
        let extend = KeyBackupGrantRequest.extend(grantID: 9, vaultIDs: [5, 4])
        #expect(extend.accepts("device.backup.grant.extend:9:4,5"))
        #expect(!extend.accepts("device.backup.grant.extend:8:4,5"))
        #expect(!extend.accepts("device.backup.grant.extend:9:4,5,6"))
        let confirm = KeyBackupGrantRequest.confirm(grantID: 9)
        #expect(confirm.accepts("device.backup.grant.confirm:9"))
        #expect(!confirm.accepts("device.backup.grant.confirm:90"))
        // Past 256 characters the node names the list by its SHA-256 (ops/BackupGrants.cpp grantVaultTarget).
        let many = Array(Int64(1000)...1100)
        let list = many.map(String.init).joined(separator: ",")
        let digest = SHA256.hash(data: Data(list.utf8)).map { String(format: "%02x", $0) }.joined()
        let long = KeyBackupGrantRequest.create(vaultIDs: many)
        #expect(long.accepts("device.backup.grant.create:7:sha256:" + digest.prefix(32)))
        #expect(!long.accepts("device.backup.grant.create:7:sha256:" + String(repeating: "0", count: 32)))
        #expect(!KeyBackupGrantRequest.create(vaultIDs: many.dropLast().map { $0 })
            .accepts("device.backup.grant.create:7:sha256:" + digest.prefix(32)))
    }

    @MainActor @Test func aTargetForOtherVaultsIsNeverSigned() async {
        let node = ScriptedNode()
        node.answer("device.backup.grant.create") { _ in
            .fail(.stepUpRequired(WsStepUp(family: "device.trust", target: "device.backup.grant.create:7:1,2,3,4",
                                           methods: ["device_approval"]), message: "approve"))
        }
        let signer = SoftwareApprovalKey()
        let context = ApprovalContext(nodeID: "n", serverSPKISHA256: Data(count: 32), deviceSPKISHA256: Data(count: 32))
        let outcome = await KeyBackupGrantCommands(node).approve([.create(vaultIDs: [1, 2, 3])], signer: signer,
                                                                context: context, node: "Home lab")
        #expect(outcome == .failed(KeyBackupGrantCopy.challengeMismatch(node: "Home lab")))
        #expect(node.count(of: "device.approval.challenge") == 0)
    }

    @MainActor @Test func theNodesRefusalsReadPlainly() async {
        let node = ScriptedNode()
        let context = ApprovalContext(nodeID: "n", serverSPKISHA256: Data(count: 32), deviceSPKISHA256: Data(count: 32))
        let commands = KeyBackupGrantCommands(node)
        node.answer("device.backup.grant.create") { _ in .refuse("no export permission", code: "denied") }
        #expect(await commands.approve([.create(vaultIDs: [1])], signer: SoftwareApprovalKey(), context: context,
                                       node: "Home lab")
            == .failed("This account may not back up vault keys on Home lab (it needs the encryption-key Export permission)."))
        // A step-up only the console can answer: this Mac has no approval key there.
        node.answer("device.backup.grant.create") { _ in
            .fail(.stepUpRequired(WsStepUp(family: "device.trust", target: "device.backup.grant.create:7:1",
                                           methods: ["console_approval"]), message: "approve"))
        }
        #expect(await commands.approve([.create(vaultIDs: [1])], signer: SoftwareApprovalKey(), context: context,
                                       node: "Home lab") == .needsApprovalKey)
        // Another run extended it first: covered.
        node.answer("device.backup.grant.extend") { _ in .refuse("the grant already names every one", code: "conflict") }
        #expect(await commands.approve([.extend(grantID: 7, vaultIDs: [1])], signer: SoftwareApprovalKey(),
                                       context: context, node: "Home lab") == .approved)
    }

    // MARK: Revoking

    @MainActor @Test func revokingSendsTheGrantAndTheListIsReadAgain() async throws {
        let node = ScriptedNode()
        let revoked = Shared(false)
        node.answer("device.backup.grant.list") { _ in
            .ok(["grants": [FleetSamples.json(revoked.value
                ? Self.model(revokedAt: Self.now, reason: "manual") : Self.model())]])
        }
        node.answer("device.backup.grant.revoke") { _ in
            revoked.value = true
            return .ok(["grant": FleetSamples.json(Self.model(revokedAt: Self.now, reason: "manual"))])
        }
        let queries = NodeQueries(transport: node)
        await queries.keyBackupGrants().refresh()
        guard case .grant(let grant) = queries.keyBackupGrantStatus else {
            Issue.record("no grant")
            return
        }
        #expect(grant.state == .active)

        let result = await queries.revokeKeyBackupGrant(grant.id)
        let answered = try result.get()
        #expect(answered.state == .revoked(at: Date(timeIntervalSince1970: TimeInterval(Self.now)), reason: .turnedOff))
        #expect(node.payloads(of: "device.backup.grant.revoke") == [["grant_id": 7]])
        // Nothing else was sent: no approval, no export, no 1Password call.
        #expect(node.count(of: "device.approval.challenge") == 0)

        // The list is stale now and reads the revoked grant.
        #expect(queries.keyBackupGrants().isStale)
        await queries.keyBackupGrants().refresh()
        #expect(node.count(of: "device.backup.grant.list") == 2)
        guard case .grant(let after) = queries.keyBackupGrantStatus else {
            Issue.record("no grant after revoking")
            return
        }
        #expect(!after.isLive)
    }

    @MainActor @Test func aRefusedRevokeComesBackInTheNodesWords() async {
        let node = ScriptedNode()
        node.answer("device.backup.grant.revoke") { _ in .refuse("The grant was already revoked.", code: "conflict") }
        let queries = NodeQueries(transport: node)
        let result = await queries.revokeKeyBackupGrant(7)
        guard case .failure(let error) = result else {
            Issue.record("revoke succeeded")
            return
        }
        #expect(error.message == "The grant was already revoked.")
    }
}
