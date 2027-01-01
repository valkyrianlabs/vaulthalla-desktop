#if DEBUG
import Foundation
import VHContract
import VHCore
import VHHome
import VHNodes

/// PREVIEW DATA, DEBUG only: what the models could hold, for Home's map and list (`-VHDebugHome`, DebugSnapshot). It goes
/// through the same adapter as the real figures. Every name is made up.
enum HomePreviewData: String {
    /// Everything is well and nothing moves.
    case quiet
    /// Transfers, sync in both directions and a mirror.
    case busy
    /// A server away, one that reports an error, a stalled bucket and a round that left files behind.
    case trouble
    /// Nothing paired.
    case empty

    static var scene: Self? { UserDefaults.standard.string(forKey: "VHDebugHome").flatMap(Self.init) }

    func home(now: Date) -> AppModel.Home {
        let servers = self == .empty ? [] : [northstar(now), atlas(now), studio(now)]
        let local = HomeDashboard.Local(vaults: self == .empty ? [] : [
            .init(uid: "documents", name: "Documents", storage: .managed, shownInFinder: true, state: .upToDate),
            .init(uid: "ledger", name: "Ledger", storage: .managed, shownInFinder: true, state: .upToDate),
        ])
        let realm = HomeRealm(local: local, servers: servers, now: now)
        return .init(dashboard: HomeDashboard(local: local, servers: servers.map(\.server)).including(realm.trouble), realm: realm)
    }

    private func northstar(_ now: Date) -> HomeRealm.Server {
        let vaults: [(String, Double, String?)] = [("Archive", 812, nil), ("Photos", 214, nil), ("Family tapes", 96, nil), ("Books", 12, nil), ("Music", 44, nil),
                                                   ("Scans", 3.2, nil), ("Recipes", 0.1, nil), ("Receipts", 0.4, nil), ("Mail", 7.9, nil)]
        let speeds: [Double?] = self == .busy ? [64, 12.5] : [nil, nil]
        return server("northstar", "Northstar", vaults, now: now, up: self == .busy ? 95.4 : nil, sync: [
            (1, remote("vh-archive", "Backblaze B2", now, speed: speeds[0], stalled: self == .trouble)),
            (2, remote("photos-east", "AWS", now, speed: speeds[1], failed: self == .trouble ? 3 : 0)),
            (3, remote("vh-archive", "Backblaze B2", now)),
        ], mirrors: [MirroredVault(vaultID: 3, vaultName: "Family tapes", role: .core, peer: .init(id: 1, nodeID: "atlas", name: "Atlas", revoked: false),
                                   state: .live, pendingChanges: self == .busy ? 12 : 0, linkUp: self != .trouble)])
    }

    private func atlas(_ now: Date) -> HomeRealm.Server {
        server("atlas", "Atlas", [("Backups", 48, nil), ("Sites", 14.4, nil)], reach: self == .trouble ? .offline : .online, now: now,
               sync: [(1, remote("atlas-backups", "Backblaze B2", now, speed: self == .busy ? 22 : nil, direction: "down"))])
    }

    private func studio(_ now: Date) -> HomeRealm.Server {
        server("studio", "Studio", [("Design", 5.1, nil), ("Notes", 0.04, nil)], health: self == .trouble ? "error" : "healthy", now: now,
               down: self == .busy ? 31 : nil, sync: [(1, remote("design-assets", "Cloudflare R2", now, speed: self == .busy ? 2.3 : nil))])
    }

    private func server(_ id: String, _ name: String, _ vaults: [(String, Double, String?)], health: String = "healthy",
                        reach: FleetSummary.Reachability = .online, now: Date, up: Double? = nil, down: Double? = nil,
                        sync: [(Int64, WsModel.SyncRemoteProgress)], mirrors: [MirroredVault] = []) -> HomeRealm.Server {
        var digest = NodeDigest()
        let wrong = health == "error"
        digest.health = .value(.init(WsModel.DashboardOverview(
            overallStatus: health, warningCount: 0, errorCount: wrong ? 1 : 0, checkedAt: Int64(now.timeIntervalSince1970),
            attention: wrong ? [.init(code: "db", severity: "error", cardID: "system.db", title: "The database is out of space",
                                      message: "Vaulthalla can't save changes until there is room again.")] : [], sections: [], cards: [])))
        digest.storage = .value(.init(WsModel.StorageBackendStats(
            overallStatus: "healthy", vaultCountTotal: Int64(vaults.count), localVaultCount: Int64(vaults.count), s3VaultCount: 0,
            activeVaultCount: Int64(vaults.count), inactiveVaultCount: 0, degradedVaultCount: 0, errorVaultCount: 0,
            vaults: vaults.enumerated().map { i, vault in
                .init(vaultID: Int64(i + 1), vaultName: vault.0, type: "local", active: true, allowFsWrite: true, quotaBytes: 0,
                      vaultSizeBytes: Int64(vault.1 * 1e9), backendStatus: "healthy")
            }, checkedAt: Int64(now.timeIntervalSince1970))))
        digest.conflicts = .value(0)
        return .init(.init(.init(id: NodeID(rawValue: id), name: name, reachability: reach, digest: digest)), serverNodeID: id,
                     up: up.map { $0 * 1e6 }, down: down.map { $0 * 1e6 },
                     sync: sync.map { vault, remote in
                         .init(vaultID: vault, vaultName: vaults[Int(vault) - 1].0, wholeVault: true, namesHidden: false, remotes: [remote])
                     }, mirrors: mirrors)
    }

    private func remote(_ bucket: String, _ provider: String, _ now: Date, speed: Double? = nil, direction: String = "up", stalled: Bool = false,
                        failed: Int64 = 0) -> WsModel.SyncRemoteProgress {
        let at = Int64(now.timeIntervalSince1970)
        let runs = speed != nil || stalled
        let file = WsModel.SyncFile(fileID: 1, path: "/a.mov", bytes: 9_000_000_000, direction: direction, state: "active", bytesDone: 4_000_000_000,
                                    bytesFetched: nil, bytesPerSecond: speed.map { Int64($0 * 1e6) }, startedAt: at - 900, endedAt: nil, partsRetried: 0,
                                    error: nil, retry: nil)
        let round = WsModel.SyncPass(
            run: "preview", trigger: "schedule", scoped: false, phase: "transferring", status: runs ? "running" : "error", reason: nil,
            startedAt: at - 3600, endedAt: runs ? nil : at - 300, total: .init(files: 412, bytes: 642_000_000_000),
            done: .init(files: 358, bytes: 362_000_000_000), failed: .init(files: failed, bytes: failed), waiting: .init(files: 41, bytes: 100_000_000_000),
            bytesMoved: 407_000_000_000, removals: 0, removalsDone: 0, bytesPerSecond: speed.map { Int64($0 * 1e6) }, timeLeft: nil,
            active: runs ? [file] : [], activeHidden: 0, failures: [], next: [])
        return .init(remoteID: 1, name: bucket, provider: provider, storageTier: nil, bucket: bucket, state: "active", access: "full",
                     running: runs ? round : nil, last: failed > 0 ? round : nil, next: .init(state: "scheduled", dueAt: at + 240, afterSeconds: nil))
    }
}
#endif
