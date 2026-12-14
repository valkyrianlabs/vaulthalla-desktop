import Foundation
import Testing
import VHCloud
import VHContract
import VHCore
import VHHome
import VHNodes
import VHVault

/// The opening page's rules (design/lite-node.md, step 10): when it greets instead of summing up, what This Mac and the
/// servers parts say, and what needs attention across both spaces.
@Suite struct HomeDashboardTests {
    static let a = NodeID(rawValue: "a")
    static let b = NodeID(rawValue: "b")
    static let c = NodeID(rawValue: "c")

    static func server(_ id: NodeID, _ reach: FleetSummary.Reachability, health: String? = nil,
                       attention: [(code: String, severity: String)] = [], vaults: Int? = nil, conflicts: Int64? = nil,
                       needsPairingAgain: Bool = false, incompatibility: String? = nil) -> HomeDashboard.Server {
        var digest = NodeDigest()
        if let health {
            let overview = WsModel.DashboardOverview(
                overallStatus: health,
                warningCount: Int64(attention.filter { $0.severity == "warning" }.count),
                errorCount: Int64(attention.filter { $0.severity == "error" }.count),
                checkedAt: 1_790_000_000,
                attention: attention.map {
                    .init(code: $0.code, severity: $0.severity, cardID: "system.db", title: "Title \($0.code)",
                          message: "Message \($0.code)")
                },
                sections: [], cards: [])
            digest.health = .value(NodeDigest.Health(overview))
        }
        if let vaults {
            digest.storage = .value(NodeDigest.Storage(WsModel.StorageBackendStats(
                overallStatus: "healthy", vaultCountTotal: Int64(vaults), localVaultCount: Int64(vaults), s3VaultCount: 0,
                activeVaultCount: Int64(vaults), inactiveVaultCount: 0, degradedVaultCount: 0, errorVaultCount: 0,
                vaults: (0..<vaults).map {
                    WsModel.StorageVaultBackendStats(vaultID: Int64($0), vaultName: "V\($0)", type: "local", active: true,
                                                     allowFsWrite: true, quotaBytes: 0, vaultSizeBytes: 1_000,
                                                     backendStatus: "healthy")
                },
                checkedAt: 1_790_000_000)))
        }
        if let conflicts { digest.conflicts = .value(conflicts) }
        return HomeDashboard.Server(.init(id: id, name: id.rawValue.uppercased(), reachability: reach, digest: digest),
                                    needsPairingAgain: needsPairingAgain, incompatibility: incompatibility)
    }

    static func vault(_ name: String, _ state: DesktopVaultSession.State?, storage: HomeDashboard.LocalVault.Storage = .managed,
                      finder: Bool = false, unpublished: Bool = false) -> HomeDashboard.LocalVault {
        HomeDashboard.LocalVault(uid: name.lowercased(), name: name, storage: storage, shownInFinder: finder, state: state,
                                 unpublished: unpublished)
    }

    // MARK: The greeting

    /// Worth: the owner's ask, a first launch that looks deliberate: no zeros and no empty summaries when nothing is
    /// paired and this Mac holds no vault, whether or not Desktop-held vaults are on.
    @Test func nothingPairedAndNoVaultsGreets() throws {
        let off = HomeDashboard(local: nil, servers: [])
        let welcome = try #require(off.welcome)
        #expect(welcome.unpaired.isEmpty && !welcome.offersThisMac)
        #expect(off.thisMac == nil && off.servers == nil && off.attention.isEmpty)
        #expect(!off.headline.contains("vaults on this Mac"))

        // Feature on, nothing held yet: still the greeting, which may point at This Mac.
        let on = HomeDashboard(local: .init(vaults: []), servers: [])
        #expect(on.welcome?.offersThisMac == true)
        #expect(on.thisMac == nil)
        #expect(on.headline.contains("keeps vaults on this Mac"))
    }

    /// Worth: a node saved but never paired is not "paired": the greeting stays and offers Pair This Mac for it.
    @Test func savedButUnpairedNodesKeepTheGreetingWithPairing() throws {
        let home = HomeDashboard(local: nil, servers: [Self.server(Self.a, .notPaired)], settingUpLocalServer: true)
        let welcome = try #require(home.welcome)
        #expect(welcome.unpaired.map(\.id) == [Self.a])
        #expect(welcome.connectingToLocalServer)
    }

    /// Worth: a vault placed here and waiting to sync, or a paired node, ends the greeting: there is something to show.
    @Test func anythingHeldOrPairedEndsTheGreeting() {
        #expect(HomeDashboard(local: .init(vaults: [], waitingToSync: 1), servers: []).welcome == nil)
        #expect(HomeDashboard(local: nil, servers: [Self.server(Self.a, .connecting)]).welcome == nil)
        #expect(HomeDashboard(local: nil, servers: [Self.server(Self.a, .revoked)]).welcome == nil)
    }

    // MARK: Servers only (Desktop-held vaults off)

    /// Worth: with the feature off the page never mentions this Mac's vaults, and the servers' figures are the nodes'
    /// own answers, absent (not zero) while none answered.
    @Test func serversOnlySaysNothingAboutThisMacAndNeverInventsFigures() throws {
        let waiting = HomeDashboard(local: nil, servers: [Self.server(Self.a, .online)])
        #expect(waiting.thisMac == nil)
        #expect(!waiting.headline.contains("This Mac"))
        let servers = try #require(waiting.servers)
        #expect(servers.vaultCount == nil && servers.usedBytes == nil && servers.openConflicts == nil)
        #expect(servers.rows.first?.health == .checking)

        let answered = HomeDashboard(local: nil, servers: [
            Self.server(Self.a, .online, health: "healthy", vaults: 2, conflicts: 0),
            Self.server(Self.b, .online, health: "healthy", vaults: 3, conflicts: 4),
            Self.server(Self.c, .notPaired),
        ])
        let totals = try #require(answered.servers)
        #expect(totals.vaultCount == 5 && totals.usedBytes == 5_000 && totals.openConflicts == 4)
        #expect(totals.nodeCount == 3 && totals.pairedCount == 2 && totals.onlineCount == 2 && totals.unpairedCount == 1)
        #expect(totals.rows.map(\.action) == [nil, nil, .pair])
        #expect(totals.rows[2].health == .notConnected)
        #expect(answered.headline == "2 nodes, all healthy.")
    }

    /// Worth: what a node needs comes before its findings, and only current, unattended errors and warnings count:
    /// an offline node's old findings and info notes are not attention.
    @Test func serverAttentionIsCurrentAndMostPressingFirst() {
        let home = HomeDashboard(local: nil, servers: [
            Self.server(Self.a, .online, health: "error", attention: [("db.slow", "warning"), ("db.down", "error"),
                                                                      ("db.note", "info")]),
            Self.server(Self.b, .offline, health: "error", attention: [("old", "error")]),
            Self.server(Self.c, .online, needsPairingAgain: true),
        ])
        #expect(home.attention.map(\.title) == ["Needs pairing again", "Title db.down", "Unreachable", "Title db.slow"])
        #expect(home.attention.first?.target == .pair(Self.c))
        #expect(home.servers?.rows.map(\.needsAttention) == [true, true, true])
        #expect(home.servers?.rows.map(\.action) == [nil, nil, .pairAgain])
    }

    /// Worth: a revoked Mac and an incompatible node are named once each, with the way back.
    @Test func revokedAndIncompatibleNodesSayWhatToDo() {
        let home = HomeDashboard(local: nil, servers: [
            Self.server(Self.a, .revoked),
            Self.server(Self.b, .online, incompatibility: "Needs a newer Vaulthalla on the node."),
        ])
        #expect(home.attention.map(\.tone) == [.danger, .warn])
        #expect(home.attention.map(\.target) == [.pair(Self.a), .node(Self.b)])
        #expect(home.servers?.rows.first?.action == .pairAgain)
    }

    // MARK: This Mac (Desktop-held vaults on)

    /// Worth: the This Mac part counts only what this Mac holds, says where each is stored, and puts the ones that need a
    /// person first: waiting for its key, refused, paused.
    @Test func thisMacListsItsVaultsAndWhatNeedsAPerson() throws {
        let home = HomeDashboard(local: .init(vaults: [
            Self.vault("Photos", .upToDate),
            Self.vault("Archive", .needsOwnKey(.cloudKeyEnded), storage: .ownAccount),
            Self.vault("Notes", nil, finder: true),
            Self.vault("Taxes", .refusedRoot("rollback")),
        ]), servers: [])
        #expect(home.welcome == nil && home.servers == nil)
        let mac = try #require(home.thisMac)
        #expect(mac.headline == "4 vaults")
        #expect(mac.vaults.map(\.name) == ["Archive", "Taxes", "Notes", "Photos"])
        #expect(mac.vaults.map(\.storedIn) == ["Your own storage", "Vaulthalla Cloud", "Vaulthalla Cloud", "Vaulthalla Cloud"])
        #expect(mac.vaults[2].place == "In Finder" && !mac.vaults[2].needsAttention)
        #expect(mac.detail == "2 need attention" && mac.tone == .danger)
        #expect(mac.managedCount == 3 && mac.ownAccountCount == 1 && mac.inFinderCount == 1)
        // The refused vault is the more pressing.
        #expect(home.attention.map(\.subject) == ["Taxes", "Archive"])
        #expect(home.attention.allSatisfy { $0.target == .thisMacVaults && $0.space == .thisMac })
        #expect(home.headline == "This Mac holds 4 vaults.")
    }

    /// Worth: a vault made in the person's own bucket says so, and says it is recovered by its own kit and where the
    /// person saved it, never by the account recovery key it doesn't have.
    @Test func ownBucketVaultsSayTheirKit() throws {
        let home = HomeDashboard(local: .init(vaults: [
            HomeDashboard.LocalVault(uid: "a", name: "A", storage: .ownAccount, recovery: .kitInOnePassword, state: .upToDate),
            HomeDashboard.LocalVault(uid: "b", name: "B", storage: .ownAccount, recovery: .kitKeptByYou, state: .upToDate),
            Self.vault("C", .upToDate),
        ]), servers: [])
        let mac = try #require(home.thisMac)
        #expect(mac.vaults.map(\.storedIn) == ["Your own storage", "Your own storage", "Vaulthalla Cloud"])
        #expect(mac.vaults.map(\.recoveredBy) == ["Kit in 1Password", "Kit you keep", "Recovery key"])
        #expect(mac.ownAccountCount == 2 && mac.managedCount == 1)
    }

    /// Worth: a vault whose creation isn't finished (its envelope not confirmed in its bucket) is never shown as covered
    /// by its kit, and a vault whose key never reached its storage is attention, never quiet.
    @Test func anUnfinishedKitAndAMissingKeyAreSaid() throws {
        let home = HomeDashboard(local: .init(vaults: [
            HomeDashboard.LocalVault(uid: "a", name: "A", storage: .ownAccount, recovery: .kitNotInStorageYet, state: .opening),
            HomeDashboard.LocalVault(uid: "b", name: "B", storage: .managed, recovery: .accountKey, state: .keyMissing),
        ]), servers: [])
        let mac = try #require(home.thisMac)
        #expect(mac.vaults.first { $0.name == "A" }?.recoveredBy == "Kit: not covering it yet")
        let b = try #require(mac.vaults.first { $0.name == "B" })
        #expect(b.needsAttention && b.tone == .danger && b.status == "Key missing in storage")
        #expect(home.attention.map(\.subject) == ["B"])
    }

    /// Worth: states that settle on their own (opening, syncing, the cloud preparing storage, changes not sent yet)
    /// never raise attention, and "All up to date" is said only when it is true.
    @Test func transientStatesAreNotAttention() throws {
        let busy = HomeDashboard(local: .init(vaults: [
            Self.vault("A", .opening), Self.vault("B", .syncing), Self.vault("C", .waitingForStorage(.bucketNotReady)),
            Self.vault("D", .upToDate, unpublished: true),
        ]), servers: [])
        #expect(busy.attention.isEmpty)
        #expect(busy.thisMac?.detail == nil && busy.thisMac?.tone == nil)

        let calm = HomeDashboard(local: .init(vaults: [Self.vault("A", .upToDate), Self.vault("B", .upToDate)]), servers: [])
        #expect(calm.thisMac?.detail == "All up to date" && calm.thisMac?.tone == .ok)
    }

    /// Worth: a vault placed here from the account, and the model's last problem, reach the attention list too.
    @Test func waitingVaultsAndProblemsAreAttention() {
        let home = HomeDashboard(local: .init(vaults: [], waitingToSync: 2, problem: "The cloud refused."), servers: [])
        #expect(home.thisMac?.headline == "No vaults yet")
        #expect(home.attention.map(\.title) == ["Something went wrong", "2 vaults wait to sync on this Mac"])
        // A vault placed here that this Mac doesn't hold yet is the cloud's to list (Storage), not This Mac's.
        #expect(home.attention.map(\.target) == [.thisMacVaults, .cloudStorage])
    }

    // MARK: Both

    /// Worth: the consolidation itself: both parts show, the headline covers both, and at the same tone this Mac's
    /// own items come before the servers'.
    @Test func bothSpacesConsolidate() {
        let home = HomeDashboard(
            local: .init(vaults: [Self.vault("Photos", .paused("offline"))]),
            servers: [Self.server(Self.a, .online, health: "warning", attention: [("db.slow", "warning")], vaults: 1)])
        #expect(home.thisMac != nil && home.servers != nil && home.welcome == nil)
        #expect(home.attention.map(\.space) == [.thisMac, .servers])
        #expect(home.headline == "This Mac holds 1 vault. Warnings on 1 node.")
    }
}
