#if DEBUG
import Foundation
import VHContract
import VHTransport

/// PREVIEW DATA, DEBUG only: sync progress and copies for `DebugSnapshot` (`-VHDebugSync`) and `#Preview`s. Two vaults, one
/// of them with two buckets; every name is made up.
nonisolated enum SyncPreviewData: PreviewFeature {
    enum Scene: String {
        /// Several files at once, one already failed.
        case busy
        /// One large file left, a part of it being sent again.
        case last
        /// Nothing runs, and the last round left a file behind.
        case failed
        case done
    }

    static var scene: Scene {
        UserDefaults.standard.string(forKey: "VHDebugSync").flatMap(Scene.init) ?? .busy
    }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any?
    {
        let full = transport.scenario == .full
        switch command {
        case .syncProgressSubscribe: return Ws.Sync.Progress.Subscribe.Response(now: now, vaults: full ? vaults : [])
        case .syncProgressGet: return Ws.Sync.Progress.Get.Response(now: now, vaults: full ? vaults : [])
        case .syncParityGet:
            let id = (payload as? Ws.Sync.Parity.Get.Payload)?.vaultID
            guard full, let vault = vaults.first(where: { $0.vaultID == id }) else { throw .notFound("No such vault.") }
            return WsModel.SyncVaultParity(vaultID: vault.vaultID, vaultName: vault.vaultName, wholeVault: true,
                                           namesHidden: false, remotes: vault.remotes.map(copy))
        case .syncParityMissing:
            return WsModel.SyncMissingPage(vaultID: 3, remoteID: 1, namesHidden: false, offset: 0, total: Int64(missing.count),
                                           files: missing)
        case .syncOutsideList:
            let scene = UserDefaults.standard.string(forKey: "VHDebugOutside") ?? ""
            let events = scene == "small" ? [small] : scene == "large" ? [large] : scene == "both" ? [large, small] : []
            return Ws.Sync.Outside.List.Response(now: now, events: full ? events : [], often: full && scene == "advice"
                ? [.init(vaultID: 4, vaultName: "Documents", events: 4)] : [])
        case .syncOutsideFiles: return WsModel.OutsideFiles(total: Int64(outsideFiles.count), offset: 0, files: outsideFiles)
        case .statsVaultSyncRuns:
            guard full, let ask = payload as? Ws.Stats.Vault.Sync.Runs.Payload else { throw .denied("Needs the vault's stats.") }
            let limit = Int(ask.limit?.wrapped ?? 100), before = ask.beforeID?.wrapped ?? .max
            let older = ask.vaultID == 3 ? runs.filter { $0.id < before } : []
            return Ws.Stats.Vault.Sync.Runs.Response(stats: .init(
                vaultID: ask.vaultID, runs: Array(older.prefix(limit)), limit: Int64(limit),
                nextBefore: older.count > limit ? older[limit - 1].id : nil))
        default: return nil
        }
    }

    // MARK: Recorded runs (`-VHDebugVault 3`, `-VHDebugRun <id>` opens one; vault 4 has none)

    /// 71 runs, an hour apart: 900 still runs, 897 and 896 failed, 893 stalled, 889 was cancelled and 884 never ended.
    private static let runs: [WsModel.SyncRun] = (830...900).reversed().map { (id: Int64) in
        let started = now - (900 - id) * 3_500 - 240, busy = id % 3 == 0
        var run = WsModel.SyncRun(
            id: id, runUUID: "preview-\(id)", remoteID: 1, status: "success", trigger: id == 889 ? "manual" : "schedule", retryAttempt: 0,
            startedAt: started, endedAt: started + 42 + id % 7 * 31, heartbeatAt: started + 40, durationSeconds: 42 + id % 7 * 31,
            numOpsTotal: busy ? 12 : 0, numFailedOps: 0, numConflicts: 0, bytesUp: busy ? bytes(1.2) : 0, bytesDown: 0)
        switch id {
        case 886... where HealthScene.current == .vault:
            (run.status, run.numOpsTotal, run.numFailedOps, run.bytesUp) = ("error", 3, 3, 0)
            (run.errorCode, run.errorMessage) = ("AccessDenied", "AccessDenied: the bucket refused the credential")
        case 900:
            (run.status, run.endedAt, run.durationSeconds, run.heartbeatAt) = ("running", nil, nil, now - 15)
        case 896, 897:
            (run.status, run.numOpsTotal, run.numFailedOps, run.bytesUp) = ("error", 14, 3, bytes(0.4))
            (run.errorCode, run.errorMessage) = ("upstream_slow_down", "The bucket answered 503 Slow Down five times in a row")
            if id == 897 { (run.trigger, run.retryAttempt) = ("retry", 1) }
        case 893: (run.status, run.stallReason) = ("stalled", "The month’s budget for this bucket is used up")
        case 889: run.status = "cancelled"
        case 884: (run.status, run.endedAt, run.durationSeconds, run.heartbeatAt) = ("running", nil, nil, started + 95)
        default: break
        }
        return run
    }

    // MARK: Changed outside Vaulthalla (`-VHDebugOutside small|large|both|advice`, `-VHDebugOutsideFiles YES`)

    private static var small: WsModel.OutsideEvent {
        .init(id: 1, vaultID: 4, vaultName: "Documents", remoteID: 5, remoteName: "r2", provider: "Cloudflare R2", bucket: "archive-r2",
              startedAt: now - 9000, lastAt: now - 8400, files: 14, changed: 11, deleted: 2, both: 1, keptFiles: 13, keptBytes: bytes(1.2),
              notHere: 1, notFetched: 0, letGo: 0, share: 1.2, large: false, endsAt: nil, held: false, limitBytes: bytes(25),
              canHold: false, mayDecide: true)
    }

    private static var large: WsModel.OutsideEvent {
        .init(id: 2, vaultID: 3, vaultName: "Photo Archive", remoteID: 2, remoteName: "b2", provider: "Backblaze B2", bucket: "archive-b2",
              startedAt: now - 4200, lastAt: now - 3900, files: 171, changed: 0, deleted: 171, both: 0, keptFiles: 171, keptBytes: bytes(248),
              notHere: 0, notFetched: 0, letGo: 0, share: 41.5, large: true, endsAt: now + 78_000, held: false, limitBytes: bytes(25),
              canHold: true, mayDecide: true, freeBytes: bytes(1200), trashRoomBytes: bytes(88))
    }

    private static var outsideFiles: [WsModel.OutsideFiles.File] {
        typealias File = WsModel.OutsideFiles.File
        return [File(id: 1, path: "/Plans/Budget.xlsx", what: "changed", now: "bucket", mine: .init(bytes: 48_200, modifiedAt: now - 260_000),
                     theirs: .init(bytes: 51_900, modifiedAt: now - 9000), state: "kept", inBetween: 0),
                File(id: 2, path: "/Plans/Seating.pdf", what: "deleted", now: "bucket", mine: .init(bytes: 2_310_000, modifiedAt: now - 900_000),
                     theirs: nil, state: "kept", inBetween: 0),
                File(id: 3, path: "/Notes/Crew.md", what: "both", now: "server", mine: .init(bytes: 6200, modifiedAt: now - 8300),
                     theirs: .init(bytes: 5900, modifiedAt: now - 8700), state: "kept", inBetween: 0),
                File(id: 4, path: "/Scans/Lease 2019.pdf", what: "changed", now: "bucket", mine: .init(bytes: 8_400_000, modifiedAt: now - 5_000_000),
                     theirs: .init(bytes: 8_100_000, modifiedAt: now - 8500), state: "not_here", inBetween: 0)]
    }

    // MARK: Samples

    private static let gb = 1_000_000_000.0
    private static var now: Int64 { Int64(Date.now.timeIntervalSince1970) }
    private static func bytes(_ gigabytes: Double) -> Int64 { Int64(gigabytes * gb) }

    private static var vaults: [WsModel.SyncVaultProgress] {
        [.init(vaultID: 3, vaultName: "Photo Archive", wholeVault: true, namesHidden: false,
               remotes: [archive, remote(2, "b2", "Backblaze B2", nil, next: due(240))]),
         .init(vaultID: 4, vaultName: "Documents", wholeVault: true, namesHidden: false,
               remotes: [remote(5, "r2", "Cloudflare R2", nil, next: due(480))])]
    }

    private static var archive: WsModel.SyncRemoteProgress {
        let after = WsModel.SyncRemoteProgress.Next(state: "after_running", dueAt: nil, afterSeconds: 300)
        return switch scene {
        case .busy: remote(1, "aws", "AWS", "deep_archive", running: busy, next: after)
        case .last: remote(1, "aws", "AWS", "deep_archive", running: last, next: after)
        case .failed: remote(1, "aws", "AWS", "deep_archive", last: ended, next: due(200))
        case .done: remote(1, "aws", "AWS", "deep_archive", next: due(240))
        }
    }

    private static func due(_ seconds: Int64) -> WsModel.SyncRemoteProgress.Next {
        .init(state: "scheduled", dueAt: now + seconds, afterSeconds: nil)
    }

    private static func remote(_ id: Int64, _ name: String, _ provider: String, _ tier: String?, running: WsModel.SyncPass? = nil,
                               last: WsModel.SyncPass? = nil, next: WsModel.SyncRemoteProgress.Next) -> WsModel.SyncRemoteProgress {
        .init(remoteID: id, name: name, provider: provider, storageTier: tier, bucket: "archive-\(name)", state: "active",
              access: "full", running: running, last: last, next: next)
    }

    private static func file(_ id: Int64, _ name: String, _ size: Double, sent: Double = 0, speed: Double? = nil,
                             state: String = "active", retry: WsModel.SyncFile.Retry? = nil, error: String? = nil) -> WsModel.SyncFile {
        .init(fileID: id, path: "/Reels/\(name)", bytes: bytes(size), direction: "up", state: state, bytesDone: bytes(sent),
              bytesFetched: nil, bytesPerSecond: speed.map { Int64($0 * 1_000_000) }, startedAt: now - 1800,
              endedAt: error == nil ? nil : now - 240, partsRetried: retry == nil ? 0 : 3, error: error, retry: retry)
    }

    private static var dropped: WsModel.SyncFile {
        file(9, "Market street.mov", 6.2, state: "failed", error: "The connection to the provider was lost")
    }

    private static func pass(done: Int64, _ doneSize: Double, moved: Double, failed: [WsModel.SyncFile], waiting: Int64, _ waitingSize: Double,
                             speed: Double, left: WsModel.SyncTimeLeft, active: [WsModel.SyncFile]) -> WsModel.SyncPass {
        .init(run: "preview", trigger: "schedule", scoped: false, phase: "transferring", status: "running", reason: nil,
              startedAt: now - 11_400, endedAt: nil, total: .init(files: 412, bytes: bytes(642)),
              done: .init(files: done, bytes: bytes(doneSize)),
              failed: .init(files: Int64(failed.count), bytes: failed.reduce(0) { $0 + $1.bytes }),
              waiting: .init(files: waiting, bytes: bytes(waitingSize)), bytesMoved: bytes(moved), removals: 0, removalsDone: 0,
              bytesPerSecond: Int64(speed * 1_000_000), timeLeft: left, active: active, activeHidden: 0, failures: failed, next: [])
    }

    private static var busy: WsModel.SyncPass {
        pass(done: 358, 362.4, moved: 407.1, failed: [dropped], waiting: 49, 187.9, speed: 52,
             left: .init(lowSeconds: 6600, highSeconds: 10_800,
                         alone: .init(files: 1, bytes: bytes(15), seconds: 1700, bytesPerSecond: 8_800_000)),
             active: [file(5, "Harbour at dawn, reel 4.mov", 38.4, sent: 24.6, speed: 14),
                      file(6, "Workshop interviews.mov", 19, sent: 7.8, speed: 13),
                      file(7, "Garden, four seasons.mov", 12.5, sent: 10.9, speed: 12),
                      file(8, "Night train.mov", 15.6, sent: 1.4, speed: 13)])
    }

    private static var last: WsModel.SyncPass {
        let retry = WsModel.SyncFile.Retry(part: 306, parts: 614, attempt: 2, attempts: 6, nextTryAt: now + 7, cause: "connection")
        return pass(done: 411, 603.6, moved: 622.7, failed: [], waiting: 0, 0, speed: 8.7,
                    left: .init(lowSeconds: 2000, highSeconds: 2500,
                                alone: .init(files: 1, bytes: bytes(19.3), seconds: 2200, bytesPerSecond: 8_700_000)),
                    active: [file(5, "Harbour at dawn, reel 4.mov", 38.4, sent: 19.1, speed: 8.7, state: "retrying", retry: retry)])
    }

    private static var ended: WsModel.SyncPass {
        var pass = busy
        pass.status = "error"
        pass.phase = nil
        pass.endedAt = now - 100
        pass.done = .init(files: 411, bytes: bytes(635.8))
        pass.waiting = .init(files: 0, bytes: 0)
        pass.active = []
        pass.timeLeft = nil
        pass.bytesPerSecond = nil
        return pass
    }

    private static func copy(_ remote: WsModel.SyncRemoteProgress) -> WsModel.SyncRemoteParity {
        typealias Tally = WsModel.SyncTally
        typealias Missing = WsModel.SyncRemoteParity.MissingItem
        let all = remote.remoteID == 5 ? Tally(files: 1204, bytes: bytes(8.4)) : Tally(files: 412, bytes: bytes(642))
        var held = all
        var lacks: [Missing] = []
        if remote.remoteID == 1 {
            switch scene {
            case .busy:
                held = Tally(files: 358, bytes: bytes(362.4))
                lacks = [Missing(reason: "failed", files: 1, bytes: bytes(6.2)), Missing(reason: "sending", files: 4, bytes: bytes(85.5)),
                         Missing(reason: "waiting", files: 49, bytes: bytes(187.9))]
            case .last:
                held = Tally(files: 411, bytes: bytes(603.6))
                lacks = [Missing(reason: "sending", files: 1, bytes: bytes(38.4))]
            case .failed:
                held = Tally(files: 411, bytes: bytes(635.8))
                lacks = [Missing(reason: "failed", files: 1, bytes: bytes(6.2))]
            case .done: break
            }
        }
        let own = remote.remoteID == 1 && scene != .done ? Tally(files: 31, bytes: bytes(84)) : Tally(files: 0, bytes: 0)
        let listed = remote.remoteID == 1 ? Tally(files: 0, bytes: 0) : held
        return .init(remoteID: remote.remoteID, name: remote.name, provider: remote.provider, storageTier: remote.storageTier,
                     bucket: remote.bucket, state: remote.state, access: remote.access, all: all, held: held,
                     proof: .init(listed: listed,
                                  checksum: Tally(files: held.files - own.files - listed.files, bytes: held.bytes - own.bytes - listed.bytes),
                                  records: own),
                     missing: lacks, listedAt: remote.remoteID == 1 ? nil : now - 7200,
                     lastSuccessAt: remote.remoteID == 1 && scene != .done ? now - 4 * 86_400 : now - 900, surveyedAt: now)
    }

    private static var missing: [WsModel.SyncMissingPage.File] {
        [.init(fileID: 9, path: "/Reels/Market street.mov", bytes: bytes(6.2), bytesDone: 0, reason: "failed",
               error: "The connection to the provider was lost"),
         .init(fileID: 5, path: "/Reels/Harbour at dawn, reel 4.mov", bytes: bytes(38.4), bytesDone: bytes(24.6), reason: "sending", error: nil),
         .init(fileID: 10, path: "/Reels/Lighthouse.mov", bytes: bytes(21.3), bytesDone: 0, reason: "waiting", error: nil)]
    }
}
#endif
