#if DEBUG
import Foundation
import Synchronization
import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// PREVIEW DATA, DEBUG only: "Offsite Backup (preview)" (vault 3) with some files on the server's disk and some in its
/// buckets only, after the console's scripted server (`server-space.spec.ts`). Keeping, freeing and the limit work on
/// this small model; nothing reaches a real node. `-VHDebugServerSpace <scene>` picks what Vault Settings shows
/// (DebugSnapshot).
nonisolated enum ServerSpacePreviewData: PreviewFeature {
    enum Scene: String, Sendable {
        /// A limit that can't be met.
        case unmet
        /// No limit.
        case unlimited
        /// A vault mirrored with another server: nothing can leave.
        case cannot
        /// Somebody else's download runs.
        case busy

        static let chosen = Scene(rawValue: UserDefaults.standard.string(forKey: "VHDebugServerSpace") ?? "") ?? .unmet
    }

    static let vaultID: Int64 = 3
    private static let gb: Int64 = 1_000_000_000

    private struct Row {
        var name: String
        var size: Int64
        var here: Bool
        var kept = false
        var isFolder = false
        var mime: String?
        /// Every copy in the buckets is archived.
        var isArchived: Bool { name.hasPrefix("tape") }
        var path: String { "/\(name)" }
    }

    private struct Model {
        var rows = [
            Row(name: "Photos (preview)", size: 9 * gb, here: true, kept: true, isFolder: true),
            Row(name: "birthday (preview).mp4", size: 4 * gb, here: true, kept: true, mime: "video/mp4"),
            Row(name: "holiday (preview).mp4", size: 23 * gb, here: false, mime: "video/mp4"),
            Row(name: "letter (preview).txt", size: 1_200, here: false, mime: "text/plain"),
            Row(name: "notes (preview).txt", size: 1_200, here: true, mime: "text/plain"),
            Row(name: "tape-01 (preview).mkv", size: 20 * gb, here: true, mime: "video/x-matroska"),
            Row(name: "wedding (preview).mp4", size: 12 * gb, here: true, mime: "video/mp4"),
        ]
        var scene: Scene
        var limit: Int64?
        var job: WsModel.FsLocalJob?
        var nextJob: Int64 = 40

        init(_ scene: Scene) {
            self.scene = scene
            limit = scene == .unlimited || scene == .cannot ? nil : 100 * gb
            if scene == .busy {
                job = .init(id: 39, kind: WsModel.FsLocalJob.Kind.keep, path: "/holiday (preview).mp4", folder: false,
                            startedBy: "ada", startedAt: stamp(ago: 240), done: count(0, 9 * gb), total: count(1, 23 * gb),
                            stopping: false)
            }
        }
    }

    private static let model = Mutex(Model(.chosen))

    /// Starts over with a scene, for a `#Preview`.
    static func reset(_ scene: Scene) { model.withLock { $0 = Model(scene) } }

    static func setLimit(_ limit: Int64?) { model.withLock { $0.limit = limit } }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any? { try answer(command, payload) }

    /// Also Files' own preview transport's.
    static func answer(_ command: WsCommand, _ payload: some Sendable) throws(WsError) -> Any? {
        switch command {
        case .fsLocalStatus:
            return Ws.Fs.Local.Status.Response(status: model.withLock { status($0) })
        case .fsLocalJobGet:
            guard (payload as? Ws.Fs.Local.Job.Get.Payload)?.vaultID == vaultID else {
                return Ws.Fs.Local.Job.Get.Response(job: nil)
            }
            return Ws.Fs.Local.Job.Get.Response(job: model.withLock { advance(&$0) })
        case .fsLocalJobStop:
            let job = model.withLock { model in
                model.job?.stopping = true
                return model.job
            }
            guard let job, job.finishedAt == nil else {
                throw .refused(code: "local_job_not_running", message: "No such job is running.")
            }
            return Ws.Fs.Local.Job.Stop.Response(job: job)
        case .fsKeepShow:
            guard let p = payload as? Ws.Fs.Keep.Show.Payload else { throw .invalid("Bad payload.") }
            return Ws.Fs.Keep.Show.Response(view: view(try row(p.path)))
        case .fsKeepClear:
            guard let p = payload as? Ws.Fs.Keep.Clear.Payload else { throw .invalid("Bad payload.") }
            return Ws.Fs.Keep.Clear.Response(view: view(try change(p.path) { $0.kept = false }))
        case .fsKeepSet:
            guard let p = payload as? Ws.Fs.Keep.Set.Payload else { throw .invalid("Bad payload.") }
            let row = try row(p.path)
            guard p.apply?.wrapped == true else { return Ws.Fs.Keep.Set.Response(report: keepReport(row), job: nil) }
            let kept = try change(p.path) { $0.kept = p.keep?.wrapped ?? true }
            guard kept.kept, !kept.here else {
                return Ws.Fs.Keep.Set.Response(report: keepReport(kept, set: true), job: nil)
            }
            return Ws.Fs.Keep.Set.Response(report: keepReport(row), job: try begin(WsModel.FsLocalJob.Kind.keep, row))
        case .fsFree:
            guard let p = payload as? Ws.Fs.Free.Payload else { throw .invalid("Bad payload.") }
            let row = try row(p.path)
            let report = freeReport(row, archivedOk: p.archivedOk?.wrapped == true)
            guard p.apply?.wrapped == true, report.goes.files > 0 else { return Ws.Fs.Free.Response(report: report, job: nil) }
            return Ws.Fs.Free.Response(report: report, job: try begin(WsModel.FsLocalJob.Kind.free, row))
        case .fsMetadata:
            guard let p = payload as? Ws.Fs.Metadata.Payload, p.vaultID == vaultID else { return nil }
            let row = try row(p.path ?? "/")
            var base = FilesPreviewTransport.base(entry(row))
            base.onDisk = row.here
            base.kept = row.kept
            base.remotes = [
                .init(id: 1, name: "aws", state: WsModel.FsRemoteCopy.State.current, verified: true,
                      archive: WsModel.FsRemoteCopy.Archive.archived),
                .init(id: 2, name: "b2", state: row.isArchived ? WsModel.FsRemoteCopy.State.pending
                      : WsModel.FsRemoteCopy.State.current, verified: true,
                      archive: row.isArchived ? nil : WsModel.FsRemoteCopy.Archive.readable),
            ]
            return Ws.Fs.Metadata.Response(vault: "Offsite Backup (preview)", path: row.path, entry: base)
        default:
            return nil
        }
    }

    /// The vault's root folder for Files.
    static var files: [WsModel.FsEntry] { model.withLock { $0.rows.map(entry) } }

    // MARK: The model

    private static func row(_ path: String) throws(WsError) -> Row {
        guard let row = model.withLock({ $0.rows.first { $0.path == path } }) else {
            throw .notFound("No such file or folder (preview).")
        }
        return row
    }

    private static func change(_ path: String, _ edit: @Sendable (inout Row) -> Void) throws(WsError) -> Row {
        model.withLock { model in
            for index in model.rows.indices where model.rows[index].path == path { edit(&model.rows[index]) }
        }
        return try row(path)
    }

    private static func begin(_ kind: String, _ row: Row) throws(WsError) -> WsModel.FsLocalJob {
        let begun: WsModel.FsLocalJob? = model.withLock { model in
            if let job = model.job, job.finishedAt == nil { return nil }
            model.nextJob += 1
            let job = WsModel.FsLocalJob(id: model.nextJob, kind: kind, path: row.path, folder: row.isFolder,
                                         startedBy: "admin", startedAt: stamp(ago: 0), done: count(0, 0),
                                         total: count(1, row.size), stopping: false)
            model.job = job
            return job
        }
        guard let begun else {
            throw .refused(code: "local_job_running", message: "The vault is already downloading or freeing files.")
        }
        return begun
    }

    /// A quarter further each time it is asked about; the other person's job never ends.
    private static func advance(_ model: inout Model) -> WsModel.FsLocalJob? {
        guard var job = model.job, job.finishedAt == nil, job.startedBy != "ada" else { return model.job }
        job.done.bytes += job.total.bytes / 4
        if job.stopping || job.done.bytes >= job.total.bytes, let index = model.rows.firstIndex(where: { $0.path == job.path }) {
            let isDone = !job.stopping
            let why = isDone ? nil : "admin stopped it"
            job.finishedAt = stamp(ago: 0)
            let size = model.rows[index].size
            if isDone { job.done = job.total }
            if job.kind == WsModel.FsLocalJob.Kind.keep {
                var report = keepReport(model.rows[index], set: true)
                if isDone { model.rows[index].here = true }
                report.fetched = isDone ? count(1, size) : count(0, 0)
                report.left = isDone ? count(0, 0) : count(1, size)
                report.stopped = why
                job.keep = report
            } else {
                var report = freeReport(model.rows[index], archivedOk: true)
                if isDone { model.rows[index].here = false }
                report.freed = isDone ? count(1, size) : count(0, 0)
                report.left = isDone ? 0 : 1
                report.stopped = why
                job.free = report
            }
        }
        model.job = job
        return job
    }

    // MARK: Answers

    private static func count(_ files: Int64, _ bytes: Int64) -> WsModel.FsFileCount { .init(files: files, bytes: bytes) }
    private static func stamp(ago seconds: TimeInterval) -> String { Date.now.addingTimeInterval(-seconds).formatted(.iso8601) }

    private static func entry(_ row: Row) -> WsModel.FsEntry {
        var entry = row.isFolder
            ? FilesPreviewTransport.folder(row.name, at: VaultPath(normalizing: row.path), files: 12, folders: 1)
            : FilesPreviewTransport.file(row.name, at: .root, size: row.size, days: 6, mime: row.mime)
        if !row.isFolder { entry.onDisk = row.here }
        entry.kept = row.kept
        return entry
    }

    private static func view(_ row: Row) -> WsModel.FsKeepView {
        .init(path: row.path, folder: row.isFolder, kept: row.kept, from: row.kept ? row.path : nil, below: [],
              files: count(1, row.size), onDisk: row.here ? count(1, row.size) : count(0, 0), remotes: [])
    }

    private static func keepReport(_ row: Row, set: Bool = false) -> WsModel.FsKeepSet {
        .init(view: view(row), set: set, toFetch: row.here ? count(0, 0) : count(1, row.size),
              sources: row.here ? [] : [.init(name: "b2", files: 1, bytes: row.size, cost: "0.2300")], currency: "USD",
              freeSpace: 80 * gb, archived: count(0, 0), archivedFiles: [], unavailable: count(0, 0), fetched: count(0, 0),
              failed: 0, failures: [], left: count(0, 0))
    }

    private static func freeReport(_ row: Row, archivedOk: Bool) -> WsModel.FsFree {
        let goes = row.here && !row.kept && (!row.isArchived || archivedOk)
        let reason = row.kept ? WsModel.FsFree.Stay.Reason.kept : WsModel.FsFree.Stay.Reason.archived
        return .init(
            files: count(1, row.size), onDisk: row.here ? count(1, row.size) : count(0, 0),
            goes: goes ? count(1, row.size) : count(0, 0),
            stays: goes || !row.here ? [] : [.init(reason: reason, text: "", files: 1, bytes: row.size, paths: [row.path])],
            readBack: count(0, 0), currency: "USD",
            archivedOnly: goes && row.isArchived ? count(1, row.size) : count(0, 0),
            archivedConditions: goes && row.isArchived ? ["A restore from “aws” takes up to 48 hours and costs about $0.02 per GB."] : [],
            freed: count(0, 0), left: 0)
    }

    private static func status(_ model: Model) -> WsModel.FsLocalStatus {
        let mirrored = model.scene == .cannot
        return .init(
            cannot: mirrored ? .init(reason: WsModel.FsLocalStatus.Cannot.Reason.mirrored, text: "mirrored") : nil,
            files: count(5_210, 480 * gb), onDisk: mirrored ? count(5_210, 480 * gb) : count(1_840, 131 * gb),
            kept: mirrored ? count(0, 0) : count(310, 96 * gb), limitBytes: model.limit,
            checked: model.limit.map { limit in
                .init(at: stamp(ago: 300), onDiskBytes: 131 * gb,
                      stays: limit >= 131 * gb ? [] : [.init(reason: "kept", files: 310, bytes: 96 * gb),
                                                       .init(reason: "not_uploaded", files: 12, bytes: 35 * gb)])
            })
    }

    // MARK: Previews

    /// The sheet for `action` on the files whose names start with `names`.
    @MainActor static func sheet(_ action: ServerSpaceAction, _ names: String..., scene: Scene = .unmet) -> some View {
        reset(scene)
        let model = PreviewSamples.liveModel()
        let items = files.map { FileItem(entry: $0, in: .root) { _, isDirectory in isDirectory ? "Folder" : "File" } }
            .filter { item in names.contains { item.name.hasPrefix($0) } }
        return Group {
            if let queries = model.liveQueries(for: PreviewSamples.nodes[1]) {
                ServerSpaceSheet(request: .init(action: action, items: items, vaultID: vaultID,
                                                vaultName: "Offsite Backup (preview)"), queries: queries)
                    .environment(queries)
            }
        }
        .environment(model)
        .vaulthallaCanvas()
        .preferredColorScheme(.dark)
    }

    @MainActor static func settings(_ scene: Scene) -> some View {
        reset(scene)
        return VaultBucketsPreviewData.sheet(.one) { vault, _, node, queries in
            VaultSettingsSheet(vault: vault, node: node, queries: queries, tab: .space)
        }
    }
}

#Preview("Keep on Server (preview data)") { ServerSpacePreviewData.sheet(.keep, "holiday") }
#Preview("Keep on Server while busy (preview data)") { ServerSpacePreviewData.sheet(.keep, "holiday", scene: .busy) }
#Preview("Stop Keeping (preview data)") { ServerSpacePreviewData.sheet(.stopKeeping, "birthday") }
#Preview("Free Server Space (preview data)") { ServerSpacePreviewData.sheet(.free, "birthday", "tape", "wedding") }
#Preview("Server Space, limit not met (preview data)") { ServerSpacePreviewData.settings(.unmet) }
#Preview("Server Space, no limit (preview data)") { ServerSpacePreviewData.settings(.unlimited) }
#Preview("Server Space, nothing can go (preview data)") { ServerSpacePreviewData.settings(.cannot) }
#Preview("Server Space, a job runs (preview data)") { ServerSpacePreviewData.settings(.busy) }
#endif
