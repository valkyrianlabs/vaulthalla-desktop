#if DEBUG
import Foundation
import VHContract
import VHCore
import VHHome
import VHNodes

/// PREVIEW DATA, DEBUG only: what the models could hold, for Home's map and list (`-VHDebugHome`, DebugSnapshot). It goes
/// through the same adapter as the real figures, and what happens is found by the same comparison (``HomePulse``). Every
/// name is made up.
enum HomePreviewData: String {
    /// Everything is well and nothing moves.
    case quiet
    /// Transfers, sync in both directions and a mirror.
    case busy
    /// A server away, one that reports an error, a stalled bucket and a round that left files behind.
    case trouble
    /// Nothing paired.
    case empty
    /// Files to and from one bucket at once, and this Mac's own vault sending through Finder.
    case twoWays
    /// What can happen: how it was before, and after three seconds how it is since.
    case started, finished, failed, stalled, warned, alarmed, cleared, lost, found
    /// A lot at once.
    case storm
    /// All of it, one after the other, for a recording.
    case story

    static var scene: Self? { UserDefaults.standard.string(forKey: "VHDebugHome").flatMap(Self.init) }

    /// How things stand at one moment.
    private struct Stage {
        enum Backups { case idle, syncing, both, finished, failed, stalled }
        var isBusy = false, isTrouble = false, isEmpty = false
        var backups = Backups.idle
        var isAtlasAway = false
        /// The severity of Studio's finding.
        var finding: String?
    }

    private var stages: [Stage] {
        let calm = Stage(), syncing = Stage(backups: .syncing), warned = Stage(finding: "warning"), away = Stage(isAtlasAway: true)
        return switch self {
        case .quiet: [calm]
        case .busy: [Stage(isBusy: true, backups: .syncing)]
        case .trouble: [Stage(isTrouble: true, isAtlasAway: true, finding: "error")]
        case .empty: [Stage(isEmpty: true)]
        case .twoWays: [Stage(isBusy: true, backups: .both)]
        case .started: [calm, syncing]
        case .finished: [syncing, Stage(backups: .finished)]
        case .failed: [syncing, Stage(backups: .failed)]
        case .stalled: [syncing, Stage(backups: .stalled)]
        case .warned: [calm, warned]
        case .alarmed: [calm, Stage(finding: "error")]
        case .cleared: [warned, calm]
        case .lost: [calm, away]
        case .found: [away, calm]
        case .storm: [calm, Stage(isBusy: true, backups: .both, finding: "warning")]
        case .story: [calm, syncing, Stage(backups: .finished), warned, calm, Stage(backups: .stalled), syncing, Stage(backups: .failed), away, calm,
                      Stage(isBusy: true, backups: .both), Stage(isBusy: true, backups: .both, finding: "error")]
        }
    }

    private static var step = 0

    /// Goes on to what happens next, and calls `changed` each time.
    static func play(_ changed: () -> Void) async {
        guard let scene else { return }
        for next in scene.stages.indices.dropFirst() {
            do { try await Task.sleep(for: .seconds(scene == .story ? 4 : 3)) } catch { return }
            step = next
            changed()
        }
    }

    func home(now: Date) -> AppModel.Home {
        let stages = stages, stage = stages[min(Self.step, stages.count - 1)]
        let servers = stage.isEmpty ? [] : [northstar(stage, now), atlas(stage, now), studio(stage, now)]
        let local = HomeDashboard.Local(vaults: stage.isEmpty ? [] : [
            .init(uid: "documents", name: "Documents", storage: .managed, shownInFinder: true, state: .upToDate, up: stage.isBusy ? 4.8e6 : nil),
            .init(uid: "ledger", name: "Ledger", storage: .managed, shownInFinder: true, state: .upToDate),
        ])
        let realm = HomeRealm(local: local, servers: servers, now: now)
        return .init(dashboard: HomeDashboard(local: local, servers: servers.map(\.server)).including(realm.trouble), realm: realm)
    }

    private func northstar(_ stage: Stage, _ now: Date) -> HomeRealm.Server {
        let vaults: [(String, Double, String?)] = [("Archive", 812, nil), ("Photos", 214, nil), ("Family tapes", 96, nil), ("Books", 12, nil), ("Music", 44, nil),
                                                   ("Scans", 3.2, nil), ("Recipes", 0.1, nil), ("Receipts", 0.4, nil), ("Mail", 7.9, nil)]
        return server("northstar", "Northstar", vaults, now: now, up: stage.isBusy ? 95.4 : nil, sync: [
            (1, remote("vh-archive", "Backblaze B2", now, up: stage.isBusy ? 64 : nil, stalled: stage.isTrouble)),
            (2, remote("photos-east", "AWS", now, up: stage.isBusy ? 12.5 : nil, failed: stage.isTrouble ? 3 : 0)),
            (3, remote("vh-archive", "Backblaze B2", now)),
        ], mirrors: [MirroredVault(vaultID: 3, vaultName: "Family tapes", role: .core, peer: .init(id: 1, nodeID: "atlas", name: "Atlas", revoked: false),
                                   state: .live, pendingChanges: stage.isBusy ? 12 : 0, linkUp: !stage.isAtlasAway)], carried: [1: 420, 2: 36])
    }

    private func atlas(_ stage: Stage, _ now: Date) -> HomeRealm.Server {
        let backups = switch stage.backups {
        case .idle: remote("atlas-backups", "Backblaze B2", now)
        case .syncing: remote("atlas-backups", "Backblaze B2", now, down: 22)
        case .both: remote("atlas-backups", "Backblaze B2", now, up: 9, down: 22)
        case .finished: remote("atlas-backups", "Backblaze B2", now, finished: true)
        case .failed: remote("atlas-backups", "Backblaze B2", now, failed: 3)
        case .stalled: remote("atlas-backups", "Backblaze B2", now, stalled: true)
        }
        return server("atlas", "Atlas", [("Backups", 48, nil), ("Sites", 14.4, nil)], reach: stage.isAtlasAway ? .offline : .online, now: now,
                      sync: [(1, backups)], carried: [1: 2.6])
    }

    private func studio(_ stage: Stage, _ now: Date) -> HomeRealm.Server {
        server("studio", "Studio", [("Design", 5.1, nil), ("Notes", 0.04, nil)], health: stage.finding ?? "healthy", now: now,
               down: stage.isBusy ? 31 : nil, sync: [(1, remote("design-assets", "Cloudflare R2", now, up: stage.isBusy ? 2.3 : nil))])
    }

    private func server(_ id: String, _ name: String, _ vaults: [(String, Double, String?)], health: String = "healthy",
                        reach: FleetSummary.Reachability = .online, now: Date, up: Double? = nil, down: Double? = nil,
                        sync: [(Int64, WsModel.SyncRemoteProgress)], mirrors: [MirroredVault] = [], carried: [Int64: Double] = [:]) -> HomeRealm.Server {
        var digest = NodeDigest()
        let wrong = health != "healthy", isError = health == "error"
        digest.health = .value(.init(WsModel.DashboardOverview(
            overallStatus: health, warningCount: wrong && !isError ? 1 : 0, errorCount: isError ? 1 : 0, checkedAt: Int64(now.timeIntervalSince1970),
            attention: wrong ? [.init(code: "db", severity: health, cardID: "system.db",
                                      title: isError ? "The database is out of space" : "The database runs out of space",
                                      message: "Vaulthalla can't save changes \(isError ? "until there is room again" : "once it is full").")] : [], sections: [], cards: [])))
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
                     }, mirrors: mirrors, runs: carried.mapValues { Self.runs($0, now) })
    }

    /// Two runs of today that carried so many gigabytes.
    private static func runs(_ gigabytes: Double, _ now: Date) -> SyncRunHistory {
        var history = SyncRunHistory()
        let at = Int64(now.timeIntervalSince1970)
        func run(_ id: Int64, _ share: Double, _ ago: Int64) -> WsModel.SyncRun {
            .init(id: id, runUUID: "preview-\(id)", remoteID: 1, status: "success", trigger: "schedule", retryAttempt: 0, startedAt: at - ago, endedAt: at - ago + 1_800,
                  durationSeconds: 1_800, numOpsTotal: 40, numFailedOps: 0, numConflicts: 0, bytesUp: Int64(gigabytes * share * 1e9), bytesDown: 0)
        }
        history.take(newest: .init(vaultID: 1, runs: [run(2, 0.9, 7_200), run(1, 0.1, 50_000)], limit: SyncRunHistory.page))
        return history
    }

    private func remote(_ bucket: String, _ provider: String, _ now: Date, up: Double? = nil, down: Double? = nil, stalled: Bool = false,
                        failed: Int64 = 0, finished: Bool = false) -> WsModel.SyncRemoteProgress {
        let at = Int64(now.timeIntervalSince1970)
        let runs = up != nil || down != nil || stalled
        func file(_ direction: String, _ speed: Double?) -> WsModel.SyncFile {
            .init(fileID: direction == "up" ? 1 : 2, path: "/a.mov", bytes: 9_000_000_000, direction: direction, state: "active", bytesDone: 4_000_000_000,
                  bytesFetched: nil, bytesPerSecond: speed.map { Int64($0 * 1e6) }, startedAt: at - 900, endedAt: nil, partsRetried: 0, error: nil, retry: nil)
        }
        let files = [up.map { file("up", $0) }, down.map { file("down", $0) }, stalled ? file("up", nil) : nil].compactMap(\.self)
        let speed = runs && !stalled ? Int64(((up ?? 0) + (down ?? 0)) * 1e6) : nil
        let round = WsModel.SyncPass(
            run: "preview", trigger: "schedule", scoped: false, phase: "transferring", status: runs ? "running" : failed > 0 ? "error" : "success", reason: nil,
            startedAt: at - 3600, endedAt: runs ? nil : at - 300, total: .init(files: 412, bytes: 642_000_000_000),
            done: .init(files: 358, bytes: 362_000_000_000), failed: .init(files: failed, bytes: failed), waiting: .init(files: 41, bytes: 100_000_000_000),
            bytesMoved: 407_000_000_000, removals: 0, removalsDone: 0, bytesPerSecond: speed, timeLeft: nil,
            active: files, activeHidden: 0, failures: [], next: [])
        return .init(remoteID: 1, name: bucket, provider: provider, storageTier: nil, bucket: bucket, state: "active", access: "full",
                     running: runs ? round : nil, last: failed > 0 || finished ? round : nil, next: .init(state: "scheduled", dueAt: at + 240, afterSeconds: nil))
    }
}
#endif
