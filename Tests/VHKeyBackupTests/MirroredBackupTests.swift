import Foundation
import Testing
import VHContract
import VHCore
import VHKeyBackup
import VHNodes
import VHOnePassword
import VHTransport

/// One 1Password item per vault, however many paired nodes hold it (desktop#175): a core and its verified mirrors back
/// up into the core's item, each node keeps its own status, grant and confirmation, and nothing short of verified
/// lineage merges two nodes' backups.
///
/// Worth (all in memory: fake nodes, a fake 1Password with the helper's rules, no waits): catches a mirror that makes
/// its own item again, a merge on a shared name, id or uid alone, a detached, diverged or opaque copy treated as the
/// same vault, a lagging mirror that rolls a backup back, an older per-node item that is changed or reported covered
/// when it isn't, a confirmation sent with another node's key check, and a mirror that can't restore once its core is
/// gone.
@Suite struct MirroredBackupTests {
    static let uid = "AAAAAAAAAAAAAAAAAAAAAAAAAA"
    static let vault = OnePasswordVault(id: "op", title: "Vaulthalla", created: false)

    static func peer(_ core: String, _ vault: Int64, _ versions: [Int], anchor: String = "peer")
        -> [Int: (node: String, vault: Int64, anchor: String)]
    {
        Dictionary(uniqueKeysWithValues: versions.map { ($0, (core, vault, anchor)) })
    }

    /// The core (vault 42 on Home Lab) and its mirrors (vault 7 on Offsite, vault 9 on Cabin), both live.
    struct Fleet {
        let core: FakeKeyNode
        let a: FakeKeyNode
        let b: FakeKeyNode
        var all: [FakeKeyNode] { [core, a, b] }
    }

    static func fleet() -> Fleet {
        let keys: [Int: UInt8] = [1: 0x11, 2: 0x22]
        let core = FakeKeyNode("n-core", serverID: "srv-core", name: "Home Lab", vaults: [
            42: .init(name: "Photos", uid: uid, keys: keys, current: 2, attested: [1: 1, 2: 2]),
        ], mirrors: [
            .init(vaultID: 42, role: "core", peerNodeID: "srv-a", state: "live"),
            .init(vaultID: 42, role: "core", peerNodeID: "srv-b", state: "live"),
        ])
        let a = FakeKeyNode("n-a", serverID: "srv-a", name: "Offsite", vaults: [
            7: .init(name: "Photos", uid: uid, keys: keys, current: 2, origins: peer("srv-core", 42, [1, 2]),
                     attested: [1: 11, 2: 12]),
        ], mirrors: [.init(vaultID: 7, role: "mirror", peerNodeID: "srv-core", state: "live")])
        let b = FakeKeyNode("n-b", serverID: "srv-b", name: "Cabin", vaults: [
            9: .init(name: "Photos", uid: uid, keys: keys, current: 2, origins: peer("srv-core", 42, [1, 2]),
                     attested: [1: 21, 2: 22]),
        ], mirrors: [.init(vaultID: 9, role: "mirror", peerNodeID: "srv-core", state: "paused")])
        return Fleet(core: core, a: a, b: b)
    }

    static func rows(_ nodes: [FakeKeyNode], _ store: FakeOnePassword, in vault: OnePasswordVault = vault) async
        -> [VaultKeyRow]
    {
        let items = try? await store.listItems(onePasswordVaultID: vault.id)
        var keys: [VaultKeyRows.NodeKeys] = []
        for node in nodes {
            keys.append(.init(node: node.target, statuses: node.statuses(), mirrors: await MirrorMembership.fetch(node)))
        }
        return VaultKeyRows.rows(keys, items: items)
    }

    /// Syncs every row that wants it, nodes in `order` (by this Mac's node id).
    @discardableResult
    static func sync(_ nodes: [FakeKeyNode], _ store: FakeOnePassword, order: [String]? = nil,
                     into vault: OnePasswordVault = vault) async -> [String: VaultSyncOutcome] {
        let order = order ?? nodes.map(\.id.rawValue)
        let rows = await rows(nodes, store, in: vault).filter(\.wantsSync).sorted {
            (order.firstIndex(of: $0.nodeID.rawValue) ?? 99) < (order.firstIndex(of: $1.nodeID.rawValue) ?? 99)
        }
        return await KeyBackupSync(store: store, settings: OnePasswordSettings(account: "test"))
            .run(rows, nodes: nodes.map(\.target), into: vault)
    }

    static func row(_ rows: [VaultKeyRow], _ node: FakeKeyNode) -> VaultKeyRow {
        rows.first { $0.nodeID == node.id }!
    }

    // MARK: Convergence

    @Test(arguments: [["n-core", "n-a", "n-b"], ["n-a", "n-core", "n-b"], ["n-b", "n-a", "n-core"]])
    func aCoreAndTwoVerifiedMirrorsShareOneItem(order: [String]) async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        let outcomes = await Self.sync(fleet.all, store, order: order)
        #expect(outcomes.count == 3 && outcomes.values.allSatisfy(\.succeeded), "\(outcomes)")

        let items = try await store.listItems(onePasswordVaultID: "op")
        try #require(items.count == 1)
        let item = items[0]
        #expect(item.nodeID == "srv-core" && item.vaultUUID == "42" && item.currentVersion == 2)
        #expect(Set(item.placements.map(\.nodeID)) == ["srv-a", "srv-b"])
        // Each node recorded the backup under its own key check (its own vault id), never the core's.
        #expect(fleet.core.vault(42).exported == 2 && fleet.a.vault(7).exported == 2 && fleet.b.vault(9).exported == 2)
        #expect(item.placement(nodeID: "srv-a", vaultUUID: "7")?.keyCheck == fakeCheck(vault: "7", version: 2, byte: 0x22))
        // The mirrors' attestations are theirs, in their records.
        #expect(item.placement(nodeID: "srv-b", vaultUUID: "9")?.versions.first?.attestation == attestation(22))
        #expect(item.version(2)?.attestation == attestation(2))

        // Every node reads backed up, linked to the one item; a second sync, restart or reorder writes nothing.
        let rows = await Self.rows(fleet.all, store)
        #expect(rows.allSatisfy { $0.status == .backedUp(confirmed: true) && !$0.wantsSync })
        #expect(Self.row(rows, fleet.a).link.core?.backupNodeID == "srv-core")
        #expect(Self.row(rows, fleet.core).link == .canonical(mirrors: [
            PlacementKey(nodeID: fleet.a.id, vaultID: 7), PlacementKey(nodeID: fleet.b.id, vaultID: 9),
        ]))
        #expect(Set(rows.compactMap(\.item?.itemID)) == [item.itemID])
        let writes = await store.writes
        await Self.sync(fleet.all, store, order: order.reversed())
        #expect(await store.writes == writes)
    }

    @Test func concurrentSyncsMakeOneItem() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        async let first = Self.sync(fleet.all, store, order: ["n-a", "n-b", "n-core"])
        async let second = Self.sync(fleet.all, store, order: ["n-b", "n-core", "n-a"])
        _ = await (first, second)
        let items = try await store.listItems(onePasswordVaultID: "op")
        #expect(items.count == 1 && items[0].placements.count == 2)
    }

    @Test func differentDestinationsAreNotMerged() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        await Self.sync([fleet.core, fleet.a], store, order: ["n-core"])
        let work = OnePasswordVault(id: "op-work", title: "Work", created: false)
        await Self.sync([fleet.core, fleet.a], store, into: work)
        let home = try await store.listItems(onePasswordVaultID: "op")
        let other = try await store.listItems(onePasswordVaultID: "op-work")
        #expect(home.count == 1 && other.count == 1 && home[0].itemID != other[0].itemID)
    }

    // MARK: Rotation

    @Test func rotationKeepsWhatALaggingMirrorNeedsAndNeverRollsBack() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        await Self.sync(fleet.all, store)
        // The core rotates to v3 and no longer needs v1; Offsite hasn't applied it yet.
        fleet.core.update(42) {
            $0.keys = [2: 0x22, 3: 0x33]
            $0.current = 3
        }
        await Self.sync(fleet.all, store)
        var item = try #require(try await store.listItems(onePasswordVaultID: "op").first)
        #expect(item.currentVersion == 3 && item.version(1)?.state == .needed && item.version(2)?.state == .needed)
        var rows = await Self.rows(fleet.all, store)
        #expect(Self.row(rows, fleet.a).status == .backedUp(confirmed: true))
        #expect(Self.row(rows, fleet.core).status == .backedUp(confirmed: true))

        // Offsite syncs again while lagging: nothing moves back.
        let writes = await store.writes
        _ = await KeyBackupSync(store: store, settings: OnePasswordSettings(account: "test"))
            .run([Self.row(rows, fleet.a)], nodes: [fleet.a.target], into: Self.vault, force: true)
        item = try #require(try await store.listItems(onePasswordVaultID: "op").first)
        #expect(item.currentVersion == 3 && item.keyCheck == fakeCheck(vault: "42", version: 3, byte: 0x33))
        #expect(await store.writes == writes)

        // Offsite applies the rotation: its record moves to v3, in the same item.
        fleet.a.update(7) {
            $0.keys = [2: 0x22, 3: 0x33]
            $0.current = 3
            $0.origins = Self.peer("srv-core", 42, [2, 3])
        }
        await Self.sync(fleet.all, store)
        rows = await Self.rows(fleet.all, store)
        item = try #require(try await store.listItems(onePasswordVaultID: "op").first)
        #expect(item.placement(nodeID: "srv-a", vaultUUID: "7")?.currentVersion == 3)
        let count = try await store.listItems(onePasswordVaultID: "op").count
        #expect(item.version(1) != nil && count == 1)
        #expect(Self.row(rows, fleet.a).status == .backedUp(confirmed: true) && fleet.a.vault(7).exported == 3)
    }

    @Test func aSameVersionConflictIsReportedAndChangesNothing() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        await Self.sync([fleet.core, fleet.a], store)
        let before = try await store.listItems(onePasswordVaultID: "op")
        // Cabin's v2 is another key, though every record says it came from the core.
        fleet.b.update(9) { $0.keys[2] = 0x99 }
        let outcomes = await Self.sync(fleet.all, store)
        guard case .failed(.store, let message)? = outcomes["n-b/9"] else {
            Issue.record("Cabin's outcome: \(String(describing: outcomes["n-b/9"]))")
            return
        }
        #expect(message.lowercased().contains("different key"))
        let after = try await store.listItems(onePasswordVaultID: "op")
        #expect(after == before)
        #expect(fleet.b.vault(9).exported == nil)
    }

    // MARK: What stays separate

    /// One piece of evidence missing at a time: Offsite stays separate, with its own item, and says why.
    @Test(arguments: [
        ("not a super admin", "super admin"), ("detached", "detached copy"), ("diverged", "diverged"),
        ("core disagrees", "doesn’t list this copy"), ("origins missing", "doesn’t report where"),
        ("recovered from a kit", "Not every key"), ("another core vault", "Not every key"),
        ("minted its own version", "Not every key"), ("no node id", "node id"),
    ])
    func everyPieceOfLineageIsRequired(change: String, reason: String) async throws {
        let fleet = Self.fleet()
        switch change {
        case "not a super admin": fleet.a.state.withLock { $0.mirrors = nil }
        case "detached": fleet.a.state.withLock { $0.mirrors = [.init(vaultID: 7, role: "detached", peerNodeID: "srv-core", state: nil)] }
        case "diverged": fleet.a.state.withLock { $0.mirrors = [.init(vaultID: 7, role: "mirror", peerNodeID: "srv-core", state: "diverged")] }
        case "core disagrees": fleet.core.state.withLock { $0.mirrors = [.init(vaultID: 42, role: "core", peerNodeID: "srv-b", state: "live")] }
        case "origins missing": fleet.a.update(7) { $0.origins = [:] }
        case "recovered from a kit": fleet.a.update(7) { $0.origins = Self.peer("srv-core", 42, [1, 2], anchor: "kit") }
        case "another core vault": fleet.a.update(7) { $0.origins = Self.peer("srv-core", 43, [1, 2]) }
        case "minted its own version":
            fleet.a.update(7) {
                $0.keys[3] = 0x77
                $0.current = 3
            }
        default:
            let a = FakeKeyNode("n-a", serverID: nil, name: "Offsite", vaults: [7: fleet.a.vault(7)],
                                mirrors: fleet.a.state.withLock { $0.mirrors })
            let store = FakeOnePassword()
            let rows = await Self.rows([fleet.core, a, fleet.b], store)
            guard case .separate(let why) = Self.row(rows, a).link else {
                Issue.record("Offsite linked without its node id")
                return
            }
            #expect(why.contains(reason))
            return
        }
        let store = FakeOnePassword()
        let rows = await Self.rows(fleet.all, store)
        guard case .separate(let why) = Self.row(rows, fleet.a).link else {
            Issue.record("\(change): Offsite is \(Self.row(rows, fleet.a).link)")
            return
        }
        #expect(why.contains(reason), "\(change): \(why)")
        #expect(Self.row(rows, fleet.b).link.core?.backupNodeID == "srv-core")

        await Self.sync(fleet.all, store)
        let items = try await store.listItems(onePasswordVaultID: "op")
        #expect(items.count == 2, "\(change)")
        #expect(items.contains { $0.nodeID == "srv-a" && $0.vaultUUID == "7" && $0.placements.isEmpty })
        #expect(items.first { $0.nodeID == "srv-core" }?.placement(nodeID: "srv-a", vaultUUID: "7") == nil)
    }

    @Test func unrelatedVaultsSharingANameOrIdStayApart() async throws {
        let one = FakeKeyNode("n-1", serverID: "srv-1", name: "One", vaults: [
            42: .init(name: "Photos", uid: "UID-ONE", keys: [1: 0x11], current: 1),
        ], mirrors: [])
        let two = FakeKeyNode("n-2", serverID: "srv-2", name: "Two", vaults: [
            42: .init(name: "Photos", uid: "UID-TWO", keys: [1: 0x11], current: 1),
        ], mirrors: [])
        let store = FakeOnePassword()
        let rows = await Self.rows([one, two], store)
        #expect(rows.allSatisfy { $0.link == .alone })
        await Self.sync([one, two], store)
        let items = try await store.listItems(onePasswordVaultID: "op")
        #expect(items.count == 2)
    }

    @Test func anOpaqueCopyIsNeverAKeySourceOrMerged() async throws {
        let fleet = Self.fleet()
        // A server holding only the vault's ciphertext: the same uid, no key, no origin, no mirror row.
        let holder = FakeKeyNode("n-o", serverID: "srv-o", name: "Vault Host", vaults: [
            5: .init(name: "Photos", uid: Self.uid, keys: [:], current: 2),
        ], mirrors: [])
        let store = FakeOnePassword()
        let nodes = fleet.all + [holder]
        let rows = await Self.rows(nodes, store)
        guard case .separate = Self.row(rows, holder).link else {
            Issue.record("the opaque copy was linked")
            return
        }
        await Self.sync(nodes, store)
        let items = try await store.listItems(onePasswordVaultID: "op")
        #expect(items.count == 1 && items[0].placements.count == 2)
        #expect(holder.count("vault.keys.export") == 0)
    }

    @Test func nodesWithoutLineageKeepOneItemEach() async throws {
        // Nodes that report no uid, node id or origins (an older Vaulthalla): today's behaviour, item per node.
        let fleet = Self.fleet()
        for (node, vault) in [(fleet.core, Int64(42)), (fleet.a, 7), (fleet.b, 9)] {
            node.update(vault) {
                $0.uid = nil
                $0.origins = [:]
            }
        }
        let store = FakeOnePassword()
        await Self.sync(fleet.all, store)
        let items = try await store.listItems(onePasswordVaultID: "op")
        #expect(items.count == 3 && items.allSatisfy(\.placements.isEmpty))
    }

    // MARK: Older per-node items

    /// The item an earlier Desktop made for Offsite's copy on its own.
    static func olderItem(byte2: UInt8 = 0x22, extraV1: Bool = true) -> FakeOnePassword.Item {
        var versions: [Int: FakeOnePassword.Version] = [
            2: .init(byte: byte2, check: fakeCheck(vault: "7", version: 2, byte: byte2), state: .current, attestation: attestation(12)),
        ]
        if extraV1 {
            versions[1] = .init(byte: 0x11, check: fakeCheck(vault: "7", version: 1, byte: 0x11), state: .needed,
                                attestation: attestation(11))
        }
        return .init(id: "older-a", vault: "op", nodeID: "srv-a", nodeName: "Offsite", vaultUUID: "7", vaultName: "Photos",
                     current: 2, versions: versions)
    }

    @Test func olderPerNodeItemsAreRecordedNeverRemoved() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        await Self.sync([fleet.core, fleet.a, fleet.b], store, order: ["n-core"])
        // Back to before: only the core's item, plus Offsite's older item of its own.
        let canonical = try #require(try await store.listItems(onePasswordVaultID: "op").first)
        let fresh = FakeOnePassword()
        await fresh.put(.init(id: canonical.itemID, vault: "op", nodeID: "srv-core", nodeName: "Home Lab", vaultUUID: "42",
                              vaultName: "Photos", current: 2, versions: [
                                  1: .init(byte: 0x11, check: fakeCheck(vault: "42", version: 1, byte: 0x11), state: .needed),
                                  2: .init(byte: 0x22, check: fakeCheck(vault: "42", version: 2, byte: 0x22), state: .current),
                              ]))
        await fresh.put(Self.olderItem())
        fleet.a.update(7) { $0.exported = 2 }

        var row = Self.row(await Self.rows(fleet.all, fresh), fleet.a)
        #expect(row.olderItems.map(\.itemID) == ["older-a"] && row.coverage(of: row.olderItems[0]) == .notRecorded)
        #expect(row.wantsSync && row.item?.itemID == "older-a")

        await Self.sync(fleet.all, fresh)
        row = Self.row(await Self.rows(fleet.all, fresh), fleet.a)
        #expect(await fresh.reconciles == 1)
        #expect(row.coverage(of: row.olderItems[0]) == .covered(by: row.canonicalItem!))
        #expect(row.item?.itemID == canonical.itemID && row.status == .backedUp(confirmed: true) && !row.wantsSync)
        // The older item is still there, unchanged: archiving it is the person's choice, in 1Password.
        let older = await fresh.items["older-a"]
        let count = try await fresh.listItems(onePasswordVaultID: "op").count
        #expect(older?.versions[1]?.attestation == attestation(11) && count == 2)
        // Its attestation is in the core's item now, recorded for Offsite.
        #expect(row.canonicalItem?.placement(nodeID: "srv-a", vaultUUID: "7")?.versions.first { $0.version == 1 }?
            .attestation == attestation(11))
        await Self.sync(fleet.all, fresh)
        #expect(await fresh.reconciles == 1)
    }

    @Test func anOlderItemWithOtherKeysStaysIntactAndStopsThatVault() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        await Self.sync([fleet.core], store)
        await store.put(Self.olderItem(byte2: 0x99, extraV1: false))
        let before = await store.items["older-a"]
        let outcomes = await Self.sync([fleet.core, fleet.a], store)
        guard case .failed(.reconcile, let message)? = outcomes["n-a/7"] else {
            Issue.record("Offsite's outcome: \(String(describing: outcomes["n-a/7"]))")
            return
        }
        #expect(message.contains("doesn’t hold the same keys"))
        #expect(fleet.a.count("vault.keys.export") == 0)
        let after = await store.items["older-a"]
        #expect(after?.versions[2]?.byte == before?.versions[2]?.byte)
        let canonical = try await store.listItems(onePasswordVaultID: "op").first { $0.nodeID == "srv-core" }
        #expect(canonical?.placements.isEmpty == true)
    }

    // MARK: Restore

    @Test func aMirrorRestoresFromTheCoresItemWithTheCoreGone() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        await Self.sync(fleet.all, store)
        // The core is gone (unpaired); Offsite lost its current key.
        fleet.a.update(7) { $0.keys[2] = nil }
        let rows = await Self.rows([fleet.a, fleet.b], store)
        let row = Self.row(rows, fleet.a)
        guard case .keyUnavailable(let unavailable) = row.status else {
            Issue.record("Offsite's status: \(row.status)")
            return
        }
        #expect(unavailable.backup == .complete && row.placementRef?.vaultUUID == "7")

        let restore = KeyRestore(store: store)
        let outcome = await restore.importToNode(row, on: fleet.a.target, in: Self.vault, confirmName: "Photos",
                                                 exportedBy: "test")
        guard case .imported = outcome else {
            Issue.record("restore: \(outcome)")
            return
        }
        // Offsite got its own vault id, its own key checks and its own attestations; the core was never asked.
        let sent = try #require(fleet.a.imports.first)
        #expect(sent["vault_id"] == .integer(7))
        #expect(sent["keys"]?["key_check"] == .string(fakeCheck(vault: "7", version: 2, byte: 0x22)))
        #expect(sent["keys"]?["attestation"]?["key_id"] == .integer(12))
        #expect(fleet.core.state.withLock { $0.sent.isEmpty } || fleet.core.count("vault.keys.import") == 0)
    }

    @Test func aRecordWhoseCheckDoesNotMatchTheKeyNeverRestores() async throws {
        let fleet = Self.fleet()
        let store = FakeOnePassword()
        await Self.sync(fleet.all, store)
        fleet.a.update(7) { $0.keys[2] = nil }
        // A hand edit: Offsite's v2 check no longer matches the stored key over its vault id.
        let id = try #require(try await store.listItems(onePasswordVaultID: "op").first?.itemID)
        var item = try #require(await store.items[id])
        let index = try #require(item.placements.firstIndex { $0.nodeID == "srv-a" })
        item.placements[index].checks[2] = fakeCheck(vault: "7", version: 2, byte: 0x55)
        await store.put(item)

        let row = Self.row(await Self.rows([fleet.a], store), fleet.a)
        guard case .keyUnavailable(let unavailable) = row.status else {
            Issue.record("Offsite's status: \(row.status)")
            return
        }
        #expect(unavailable.backup == .none)
        let outcome = await KeyRestore(store: store).importToNode(row, on: fleet.a.target, in: Self.vault,
                                                                  confirmName: "Photos", exportedBy: "test")
        guard case .failed = outcome else {
            Issue.record("restored from a record that doesn't match its key: \(outcome)")
            return
        }
        #expect(fleet.a.imports.isEmpty)
    }
}
