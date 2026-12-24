#if DEBUG
import Foundation
import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// PREVIEW DATA, DEBUG only: "Offsite Backup (preview)" (vault 3) in one or two buckets, or "Family Photos (preview)"
/// (vault 1) on its way to its first, in the state a preview or `-VHDebugBuckets <scene>` asks for (DebugSnapshot).
/// Nothing is kept: a change is answered, the scene stays.
nonisolated enum VaultBucketsPreviewData: PreviewFeature {
    enum Scene: String, Sendable {
        /// Every S3 vault in one bucket: what the other previews show.
        case one
        /// AWS complete, Backblaze B2 filling.
        case filling
        /// AWS read-only because of its budget, Backblaze B2 paused.
        case limited
        /// Backblaze B2 is being removed.
        case removing
        /// Its removal stopped.
        case stopped
        /// A local vault whose key has a backup, and one whose key has none ("Documents (preview)", vault 2).
        case ready, missing
        /// The same local vault, where another vault uses "AWS archive (preview)" for its bucket.
        case shared
        /// The local vault moves to its first bucket; that stopped; it stopped for want of a price; it was ended.
        case moving, moveStopped, moveUnpriced, moveEnded
        /// It has just moved.
        case moved

        var vaultID: Int64 {
            switch self {
            case .one, .filling, .limited, .removing, .stopped: VaultBucketsPreviewData.vaultID
            case .missing: 2
            case .ready, .shared, .moving, .moveStopped, .moveUnpriced, .moveEnded, .moved: 1
            }
        }

        static let chosen = Scene(rawValue: UserDefaults.standard.string(forKey: "VHDebugBuckets") ?? "") ?? .one
    }

    static let vaultID: Int64 = 3
    private static let now = PreviewData.now

    /// The vault list with the scene's buckets on vault 3.
    static func applied(_ scene: Scene, to vaults: [WsModel.Vault]) -> [WsModel.Vault] {
        vaults.map { vault in
            var vault = vault
            if scene == .moved, vault.id == scene.vaultID {
                vault.type = WsModel.Vault.TypeValue.s3
                vault.bucket = firstBucket
                vault.apiKeyID = 3
                vault.encryptUpstream = true
            }
            if scene == .shared, vault.id == 4 { vault.apiKeyID = 3 }
            guard vault.type == WsModel.Vault.TypeValue.s3 else { return vault }
            vault.storageLayout = vault.encryptUpstream == true ? "opaque_v1" : "transparent"
            vault.remotes = buckets(of: vault, in: scene)
            return vault
        }
    }

    static func buckets(of vault: WsModel.Vault, in scene: Scene) -> [VaultBucket] {
        let name = vault.bucket ?? "vh-offsite-backup"
        if scene == .moved, vault.id == scene.vaultID {
            return [bucket(1, "aws", name, provider: "AWS", key: 3, tier: "deep_archive", state: "active", fill: nil)]
        }
        guard scene != .one, scene.vaultID == vaultID, vault.id == vaultID else {
            return [bucket(1, "aws", name, provider: "AWS", key: vault.apiKeyID ?? 1, tier: nil, state: "active", fill: nil)]
        }
        let complete = fill()
        let first = bucket(1, "aws", name, provider: "AWS", key: 1, tier: "standard_ia", state: "active", fill: complete)
        var second = bucket(2, "b2", "\(name)-b2", provider: "Backblaze B2", key: 4, tier: nil, state: "active",
                            fill: complete)
        switch scene {
        case .one, .ready, .shared, .missing, .moving, .moveStopped, .moveUnpriced, .moveEnded, .moved: break
        case .filling:
            second.state = "filling"
            second.fill = .value(fill(pending: 700, pendingBytes: 44_000_000_000, waiting: 12, waitingBytes: 4_000_000_000))
            second.lastPass = .value(.init(status: "running", startedAt: now - 240))
        case .limited:
            var limited = first
            limited.access = .init(mode: "read_only", reason: "monthly budget reached", setBy: "user:ada", setAt: now - 86_400)
            second.state = "paused"
            second.fill = .value(fill(pending: 30, pendingBytes: 2_000_000_000))
            return [limited, second]
        case .removing:
            second.state = "removing"
        case .stopped:
            second.lastPass = .value(.init(status: "error", startedAt: now - 700, finishedAt: now - 690,
                                           error: "The bucket answered 403 Forbidden for 20 files."))
        }
        return [first, second]
    }

    private static func bucket(_ id: Int64, _ name: String, _ bucket: String, provider: String, key: Int64,
                               tier: String?, state: String, fill: VaultBucket.Fill?) -> VaultBucket {
        VaultBucket(id: id, name: name, apiKeyID: key, bucket: bucket, storageTier: tier, state: state,
                    addedAt: now - 8_640_000, activeAt: now - 8_600_000, provider: provider, access: .init(mode: "full"),
                    lastPass: .value(.init(status: "success", startedAt: now - 640, finishedAt: now - 600)),
                    fill: fill.map { .value($0) })
    }

    private static func fill(pending: Int64 = 0, pendingBytes: Int64 = 0, waiting: Int64 = 0,
                             waitingBytes: Int64 = 0) -> VaultBucket.Fill {
        .init(files: 1200, bytes: 80_000_000_000, pendingFiles: pending, pendingBytes: pendingBytes,
              waitingForRestore: waiting, waitingBytes: waitingBytes, sourceUnavailable: 0, missing: 0)
    }

    static func estimate(bucket: String = "vh-offsite-backup-b2", provider: String = "Backblaze B2",
                         tier: String? = nil, started: Bool = false) -> WsModel.VaultRemoteAdd {
        .init(vaultID: vaultID, vaultName: "Offsite Backup (preview)", bucket: bucket, provider: provider,
              storageTier: tier, started: started, syncEnabled: true,
              estimate: .init(files: 1200, bytes: 80_000_000_000, diskFiles: 1000, diskBytes: 60_000_000_000,
                              fetched: [.init(remoteID: 1, remote: "aws", bucket: "vh-offsite-backup", files: 188,
                                              bytes: 16_000_000_000, estimatedCost: "1.44")],
                              upload: .init(files: 1188, bytes: 76_000_000_000, estimatedCost: "0.01"),
                              checkFiles: 1188, checkBytes: 76_000_000_000, waitingForRestore: 12,
                              waitingBytes: 4_000_000_000, sourceUnavailable: 0, missing: 0, currency: "USD"))
    }

    private static func removal(_ payload: Ws.Vault.Remote.Remove.Payload, _ vault: WsModel.Vault,
                                _ bucket: VaultBucket) -> WsModel.VaultRemoteRemoval {
        let blocked = payload.fetchFirst != true
        return .init(
            vaultID: vault.id, vaultName: vault.name, remoteID: bucket.id, remote: bucket.name, bucket: bucket.bucket,
            started: payload.confirm?.wrapped != nil,
            blockers: blocked ? [.init(code: "only_copy", message: "14 files have their only copy there")] : [],
            plan: .init(files: 1200, bytes: 80_000_000_000, held: 1170,
                        diskOnly: .init(files: 20, bytes: 1_100_000_000, paths: ["/Reports/2026/november.pdf"]),
                        onlyCopy: .init(files: 14, bytes: 3_000_000_000,
                                        paths: ["/Backups/2026-09.tar", "/Backups/2026-10.tar", "/Scans/passport.tiff"]),
                        unreadable: 0, onlyArchived: .init(files: 0, bytes: 0, paths: []),
                        trash: .init(files: 0, bytes: 0, paths: []), versions: 0, fetchCost: "0.03", currency: "USD"))
    }

    private static func status(_ vault: WsModel.Vault, in scene: Scene) -> WsModel.VaultRemoteStatus {
        var status = WsModel.VaultRemoteStatus(
            vaultID: vault.id, vaultName: vault.name, type: vault.type, remote: "attached",
            items: .init(filesPending: 0, filesSent: 0, filesFailed: 0, envelopes: 0, metadataObjects: 0, orphans: 0))
        if vault.id == scene.vaultID, let move = move(in: scene) {
            status.remote = scene == .moved ? "attached" : "attaching:\(move.state)"
            status.attach = move
            if scene == .moving || scene == .moveStopped {
                status.progress = .init(phase: move.state, filesTotal: 47_741, filesDone: 18_204, bytesTotal: 148_000_000_000,
                                        bytesDone: 56_300_000_000, bytesPerSecond: scene == .moving ? 38_000_000 : nil,
                                        etaSeconds: scene == .moving ? 2413 : nil, passes: 1, updatedAt: now)
            }
            return status
        }
        if vault.type == WsModel.Vault.TypeValue.local { status.remote = "none" }
        guard scene == .removing || scene == .stopped, vault.id == vaultID else { return status }
        let stopped = scene == .stopped
        let state = stopped ? "failed" : "hydrating"
        status.remote = "removing:\(state)"
        status.detach = .init(
            state: state, mode: "hydrate",
            removal: .value(.init(remoteID: 2, name: "b2", fetchFirst: true, archivedOk: false)),
            apiKeyID: 4, bucket: "\(vault.bucket ?? "vh-offsite-backup")-b2", startedAt: now - 700, attempts: stopped ? 5 : 1,
            items: .init(filesPending: 20, filesVerified: 1180, filesFailed: stopped ? 20 : 0, filesFetched: 14,
                         envelopes: 0, envelopesCopied: 0),
            lastError: stopped ? "The bucket answered 403 Forbidden for 20 files." : nil)
        status.progress = .init(phase: state, filesTotal: 1200, filesDone: 1180, bytesTotal: 80_000_000_000,
                                bytesDone: 78_900_000_000, bytesPerSecond: stopped ? nil : 42_000_000,
                                etaSeconds: stopped ? nil : 26, passes: 1, updatedAt: now)
        return status
    }

    private static let firstBucket = "family-photos-archive"

    /// The first bucket's row; nil in the scenes without one.
    private static func move(in scene: Scene) -> WsModel.VaultRemoteAttach? {
        typealias State = WsModel.VaultRemoteAttach.State
        let (state, error): (String, String?)
        switch scene {
        case .moving: (state, error) = (State.uploading, nil)
        case .moveStopped: (state, error) = (State.failed, "The bucket answered 403 Forbidden for 20 files.")
        case .moveUnpriced:
            (state, error) = (State.failed, "the attach's cost can't be priced (the price catalog has no price for storage tier deep_archive: its cost is unknown); start it again with --accept-unpriced to accept that")
        case .moveEnded: (state, error) = (State.aborted, nil)
        case .moved: (state, error) = (State.done, nil)
        default: return nil
        }
        return .init(state: state, origin: "byos", apiKeyID: 3, bucket: firstBucket, storageTier: "deep_archive",
                     startedAt: now - 1800, attempts: 1, acceptUnpriced: scene != .moveUnpriced,
                     doneAt: scene == .moved ? now - 600 : nil, abortedAt: scene == .moveEnded ? now - 600 : nil,
                     rotationQueued: false, lastError: error)
    }

    /// What is unfinished in a scene.
    static func operation(_ vault: WsModel.Vault, _ scene: Scene) -> BucketOperation? {
        BucketOperation(status(vault, in: scene))
    }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any?
    {
        func vault(_ id: Int64?) throws(WsError) -> WsModel.Vault {
            guard let id, let found = transport.vaults.withLock({ $0.first { $0.id == id } }) else {
                throw .notFound("No such vault.")
            }
            return found
        }
        func bucket(_ id: Nullable<Int64>?, _ vault: WsModel.Vault) throws(WsError) -> VaultBucket {
            guard let found = vault.remotes?.first(where: { $0.id == id?.wrapped }) else {
                throw .refused(code: "remote_not_found", message: "No such bucket.")
            }
            return found
        }
        switch command {
        case .vaultRemoteList:
            guard let p = payload as? Ws.Vault.Remote.List.Payload else { throw .invalid("Bad payload.") }
            let found = try vault(p.vaultID)
            return Ws.Vault.Remote.List.Response(vaultID: found.id, vaultName: found.name, remotes: found.remotes ?? [])
        case .vaultRemoteStatus:
            guard let p = payload as? Ws.Vault.Remote.Status.Payload else { throw .invalid("Bad payload.") }
            return Ws.Vault.Remote.Status.Response(vaults: [status(try vault(p.vaultID?.wrapped), in: transport.buckets)])
        case .vaultRemoteAttach:
            guard let p = payload as? Ws.Vault.Remote.Attach.Payload else { throw .invalid("Bad payload.") }
            if p.bucket.contains("full") { throw .refused(code: "bucket_not_empty", message: "The bucket isn't empty.") }
            return status(try vault(p.vaultID), in: .moving)
        case .vaultRemoteAdd:
            guard let p = payload as? Ws.Vault.Remote.Add.Payload else { throw .invalid("Bad payload.") }
            if p.bucket.contains("full") { throw .refused(code: "bucket_not_empty", message: "The bucket isn't empty.") }
            return estimate(bucket: p.bucket, provider: p.apiKeyID == 4 ? "Backblaze B2" : "AWS S3",
                            tier: p.storageTier?.wrapped, started: p.start == true)
        case .vaultRemoteSet:
            guard let p = payload as? Ws.Vault.Remote.Set.Payload else { throw .invalid("Bad payload.") }
            var changed = try bucket(p.remoteID, try vault(p.vaultID))
            if let paused = p.paused?.wrapped { changed.state = paused ? "paused" : "active" }
            if let tier = p.storageTier?.wrapped { changed.storageTier = tier == "default" ? nil : tier }
            if let rank = p.readRank { changed.readRank = rank.wrapped }
            transport.vaults.withLock { list in
                guard let index = list.firstIndex(where: { $0.id == p.vaultID }) else { return }
                list[index].remotes = list[index].remotes?.map { $0.id == changed.id ? changed : $0 }
            }
            return Ws.Vault.Remote.Set.Response(remote: changed)
        case .vaultRemoteRemove:
            guard let p = payload as? Ws.Vault.Remote.Remove.Payload else { throw .invalid("Bad payload.") }
            let found = try vault(p.vaultID)
            return removal(p, found, try bucket(p.remoteID, found))
        case .vaultRemoteAbort:
            guard let p = payload as? Ws.Vault.Remote.Abort.Payload else { throw .invalid("Bad payload.") }
            return status(try vault(p.vaultID), in: .one)
        case .storageVaultSync:
            return Ws.Storage.Vault.Sync.Response(status: "queued")
        default:
            return nil
        }
    }

    /// A sheet of the Buckets tab over the scene's vault, for a `#Preview`.
    @MainActor static func sheet<Content: View>(
        _ scene: Scene, @ViewBuilder _ content: (WsModel.Vault, [VaultBucket], Node, NodeQueries) -> Content
    ) -> some View {
        let model = PreviewSamples.liveModel()
        let node = PreviewSamples.nodes[1]
        let transport = PreviewTransport(.full, buckets: scene)
        model.usePreviewData(for: node.id, transport: transport, negotiated: PreviewSamples.negotiated)
        let vault = transport.vaults.withLock { list in list.first { $0.id == scene.vaultID } ?? list[0] }
        return Group {
            if let queries = model.liveQueries(for: node) {
                content(vault, vault.remotes ?? [], node, queries).environment(queries)
            }
        }
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
    }
}

#Preview("One bucket (preview data)") {
    VaultBucketsPreviewData.sheet(.one) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("Two buckets, one filling (preview data)") {
    VaultBucketsPreviewData.sheet(.filling) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("Paused and read-only (preview data)") {
    VaultBucketsPreviewData.sheet(.limited) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("A bucket being removed (preview data)") {
    VaultBucketsPreviewData.sheet(.removing) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("A removal that stopped (preview data)") {
    VaultBucketsPreviewData.sheet(.stopped) { vault, _, node, queries in
        VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .storage)
    }
}

#Preview("A bucket's settings (preview data)") {
    VaultBucketsPreviewData.sheet(.filling) { vault, buckets, node, queries in
        BucketSettingsSheet(vault: vault, bucket: buckets[0], node: node, queries: queries, provider: "AWS",
                            onOpen: { _ in })
    }
}
#endif
