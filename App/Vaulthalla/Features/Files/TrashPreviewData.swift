#if DEBUG
import Foundation
import Synchronization
import VHContract
import VHNodes
import VHTransport

/// PREVIEW DATA, DEBUG only: a vault's trash with every kind of entry. Restoring and emptying work on this small list;
/// nothing reaches a real node.
nonisolated enum TrashPreviewData: PreviewFeature {
    private static func item(_ id: Int64, _ path: String, _ size: Int64, ago: Int64, left: Int64, by: String? = "ada",
                             cause: String = WsModel.TrashItem.Cause.deleted, inUse: Bool = false,
                             content: String = WsModel.TrashItem.Content.here, bucket: String? = nil, cost: String? = nil,
                             conditions: [String] = [], earlierOf: String? = nil) -> WsModel.TrashItem {
        .init(id: id, path: path, name: VaultPath(normalizing: path).name, sizeBytes: size,
              trashedAt: ISO8601DateFormatter().string(from: .now.addingTimeInterval(TimeInterval(-ago))), trashedBy: by,
              cause: cause, secondsLeft: left, nameInUse: inUse, earlierContent: earlierOf != nil, file: earlierOf,
              content: content, bucket: bucket, cost: cost,
              conditions: conditions)
    }

    private static let items = Mutex<[WsModel.TrashItem]>([
        item(131, "/Taxes/2025 (preview).xlsx", 48_200, ago: 900, left: 85_500, inUse: true),
        item(130, "/Photos/Summer/beach (preview).heic", 4_100_000, ago: 7_200, left: 79_200),
        item(128, "/Letters/invitation (preview).pages", 198_000, ago: 14_400, left: 72_000,
             cause: WsModel.TrashItem.Cause.replaced, inUse: true, earlierOf: "/Letters/invitation (preview).pages"),
        item(127, "/Letters/draft (preview).pages", 312_000, ago: 21_600, left: 64_800, by: nil, cause: WsModel.TrashItem.Cause.sync),
        item(124, "/Films/holiday (preview).mp4", 2_300_000_000, ago: 50_400, left: 36_000,
             content: WsModel.TrashItem.Content.bucket, bucket: "b2", cost: "$0.02"),
        item(119, "/Films/wedding (preview).mp4", 12_000_000_000, ago: 84_000, left: 2_400,
             content: WsModel.TrashItem.Content.archived, bucket: "archive",
             conditions: ["Reading it again takes up to 12 hours and is billed."]),
    ])
    private static let keep = WsModel.TrashKeep(seconds: 86_400, serverSeconds: 86_400, leastSeconds: 3_600, bucketSeconds: 86_400,
                                               limitBytes: 200_000_000_000)
    /// Low, unless a scene of `-VHDebugHealth` says what is wrong with the server: then it is that alone.
    private static let disk: WsModel.TrashServer.Disk = HealthScene.active == nil
        ? .init(sizeBytes: 4_000_000_000_000, usedBytes: 3_960_000_000_000, freeBytes: 40_000_000_000, lowBelowBytes: 400_000_000_000,
                keptFreeBytes: 5_000_000_000, full: false,
                warning: "This server is low on disk space: 40 GB free. 12 GB of trash was emptied early.", low: true)
        : .init(sizeBytes: 4_000_000_000_000, usedBytes: 2_160_000_000_000, freeBytes: 1_840_000_000_000, lowBelowBytes: 400_000_000_000,
                keptFreeBytes: 5_000_000_000, full: false, warning: "", low: false)
    private static let server = WsModel.TrashServer(
        keep: "24h", keepSeconds: 86_400, maxSize: "5%", lowSpace: "10%", limitBytes: 200_000_000_000,
        disk: disk,
        files: 214, bytes: 61_000_000_000, hereBytes: 61_000_000_000, bucketBytes: 48_000_000_000,
        vaults: [.init(vaultID: 1, name: "Family (preview)", files: 180, bytes: 45_000_000_000, hereBytes: 45_000_000_000,
                       bucketBytes: 48_000_000_000, keepSeconds: 86_400, ownTime: false, managed: false),
                 .init(vaultID: 2, name: "Scans (preview)", files: 30, bytes: 14_000_000_000, hereBytes: 14_000_000_000, bucketBytes: 0,
                       keepSeconds: 604_800, ownTime: true, managed: false),
                 .init(vaultID: 3, name: "Studio copy (preview)", files: 4, bytes: 2_000_000_000, hereBytes: 2_000_000_000, bucketBytes: 0,
                       keepSeconds: 86_400, ownTime: false, managed: true)])

    static func answer(_ command: WsCommand, _ payload: some Sendable) throws(WsError) -> Any? {
        switch command {
        case .trashKeepGet:
            return Ws.Trash.Keep.Get.Response(keep: keep)
        case .trashCheck:
            return Ws.Trash.Check.Response(check: .init(undo: true, files: 1, tooLarge: 0, lowSpace: false,
                                                        text: "Deleted files can be restored from the trash for 24 hours.", seconds: 86_400))
        case .trashServerGet:
            return Ws.Trash.Server.Get.Response(server: server)
        case .trashList:
            let all = items.withLock { $0 }
            let bytes = all.reduce(0) { $0 + $1.sizeBytes }
            return Ws.Trash.List.Response(trash: .init(keep: keep, files: Int64(all.count), bytes: bytes, hereBytes: bytes, bucketBytes: 14_300_000_000,
                                                       items: all, currency: "USD"))
        case .trashRestore:
            guard let p = payload as? Ws.Trash.Restore.Payload else { throw .invalid("Bad payload.") }
            let back = take { p.ids.contains($0.id) }
            return Ws.Trash.Restore.Response(result: .init(
                files: back.map { .init(id: $0.id, path: $0.path, restoredTo: $0.nameInUse && p.inPlace != true ? "\($0.path) (restored)" : $0.path,
                                        inPlace: p.inPlace == true) },
                restored: Int64(back.count), failed: 0, left: []))
        case .trashEmpty:
            guard let p = payload as? Ws.Trash.Empty.Payload else { throw .invalid("Bad payload.") }
            let gone = take { p.all == true || p.ids?.contains($0.id) == true }
            return Ws.Trash.Empty.Response(result: .init(files: Int64(gone.count), bytes: gone.reduce(0) { $0 + $1.sizeBytes }, kept: 0))
        default:
            return nil
        }
    }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport) throws(WsError) -> Any? {
        try answer(command, payload)
    }

    private static func take(_ which: (WsModel.TrashItem) -> Bool) -> [WsModel.TrashItem] {
        items.withLock { all in
            let taken = all.filter(which)
            all.removeAll(where: which)
            return taken
        }
    }
}
#endif
