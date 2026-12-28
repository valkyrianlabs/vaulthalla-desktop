import Foundation
public import Observation
public import VHContract
import VHTransport

/// The vault's job as the server tells it (`fs.local.job.get`). It may be another person's, or one `vh` started.
public struct ServerSpaceJob: Identifiable, Hashable, Sendable {
    public var job: WsModel.FsLocalJob

    public init(_ job: WsModel.FsLocalJob) { self.job = job }

    /// nil once it has ended (the server keeps the last one until the next begins).
    public init?(running job: WsModel.FsLocalJob?) {
        guard let job, job.finishedAt == nil else { return nil }
        self.job = job
    }

    public var id: Int64 { job.id }

    public var title: String {
        let name = job.path == "/" ? "the whole vault" : "“\(VaultPath(normalizing: job.path).name)”"
        return switch job.kind {
        case WsModel.FsLocalJob.Kind.keep: "Getting \(name) onto the server"
        case WsModel.FsLocalJob.Kind.free: "Freeing the server's disk of \(name)"
        default: "Working on \(name)"
        }
    }

    /// 0...1; nil while the server gives no bytes to measure by.
    public var share: Double? {
        job.total.bytes > 0 ? min(max(Double(job.done.bytes) / Double(job.total.bytes), 0), 1) : nil
    }

    public var progressText: String {
        "\(job.done.files.formatted()) of \(BucketText.files(job.total.files)), \(BucketText.size(job.done.bytes)) of \(BucketText.size(job.total.bytes))"
    }
}

/// Keeping or freeing the chosen items: one after the other, because the server runs one job per vault at a time. It
/// starts only on ``start(_:vaultID:paths:)``, which the sheet calls once the person confirmed the report.
///
/// The job is the server's. ``close()`` (the sheet went away) leaves the running one alone and starts no further item;
/// ``stop()`` asks the server to end it after the file it is at.
@MainActor
@Observable
public final class ServerSpaceRun {
    public enum Work: Hashable, Sendable {
        case keep
        /// In a hybrid vault: download what isn't there and store it on disk.
        case disk
        /// With the vault's name once copies that are only left archived may go too.
        case free(archivedConfirmed: String? = nil)

        public var action: ServerSpaceAction {
            switch self {
            case .keep: .keep
            case .disk: .disk
            case .free: .free
            }
        }
    }

    static let gone = "The server was restarted meanwhile. What was done stays done. Start it again for the rest."

    public private(set) var isRunning = false
    /// The running item's job, once the server answered.
    public private(set) var job: ServerSpaceJob?
    /// Which item it is at.
    public private(set) var index = 0
    public private(set) var isStopping = false
    /// Why the last ``stop()`` didn't reach the server.
    public private(set) var stopError: String?
    public private(set) var outcomes: [ServerSpaceOutcome]?

    @ObservationIgnored private let queries: NodeQueries
    @ObservationIgnored private var startsNoMore = false
    @ObservationIgnored private var vaultID: Int64 = 0

    public init(queries: NodeQueries) { self.queries = queries }

    /// Runs the items to the end. A dropped connection says nothing about the job, so it keeps asking.
    public func start(_ work: Work, vaultID: Int64, paths: [String]) async {
        guard !isRunning, outcomes == nil, !paths.isEmpty, paths.count <= ServerSpaceAction.mostItems else { return }
        isRunning = true
        self.vaultID = vaultID
        var done: [ServerSpaceOutcome] = []
        for (position, path) in paths.enumerated() {
            if position > 0, startsNoMore { break }
            index = position
            job = nil
            let outcome = await run(work, path: path)
            done.append(outcome)
            if outcome.stopped != nil { break }
        }
        outcomes = done
        job = nil
        isRunning = false
        queries.refreshServerSpace()
    }

    /// Ends the running job after the file it is at. What it did stays done.
    public func stop() async {
        guard isRunning, !isStopping else { return }
        startsNoMore = true
        isStopping = true
        stopError = nil
        guard let job else { return }
        await stop(job.id)
    }

    private func stop(_ id: Int64) async {
        do {
            _ = try await queries.transport.send(Ws.Fs.Local.Job.Stop.self, payload: .init(vaultID: vaultID, id: id))
        } catch {
            guard error.code != "local_job_not_running" else { return }
            isStopping = false
            stopError = ServerSpaceRefusal.text(error)
        }
    }

    /// The sheet closed: the running item goes on, no other is started.
    public func close() { startsNoMore = true }

    private func run(_ work: Work, path: String) async -> ServerSpaceOutcome {
        do throws(WsError) {
            let begun: WsModel.FsLocalJob
            switch work {
            case .keep:
                let answer = try await queries.transport.send(Ws.Fs.Keep.Set.self,
                                                              payload: .init(vaultID: vaultID, path: path, apply: .value(true)))
                guard let job = answer.job else { return .init(path: path, keep: answer.report) }
                begun = job
            case .disk:
                let answer = try await queries.transport.send(
                    Ws.Fs.Store.Set.self, payload: .init(vaultID: vaultID, path: path, where: .disk, apply: .value(true)))
                guard let job = answer.job else { return .init(path: path, keep: answer.disk) }
                begun = job
            case .free(let name):
                var payload = Ws.Fs.Free.Payload(vaultID: vaultID, path: path, apply: .value(true))
                if let name {
                    payload.archivedOk = .value(true)
                    payload.confirm = .value(name)
                }
                let answer = try await queries.transport.send(Ws.Fs.Free.self, payload: payload)
                guard let job = answer.job else { return .init(path: path, free: answer.report) }
                begun = job
            }
            // Stop was pressed before the server had answered.
            if isStopping { await stop(begun.id) }
            return try await follow(begun, path: path)
        } catch {
            return .init(path: path, error: ServerSpaceRefusal.text(error))
        }
    }

    private func follow(_ begun: WsModel.FsLocalJob, path: String) async throws(WsError) -> ServerSpaceOutcome {
        var latest = begun
        job = ServerSpaceJob(begun)
        while latest.finishedAt == nil {
            // Nobody looks at the figures any more once the sheet is gone.
            do { try await queries.time.sleep(startsNoMore && !isStopping ? .seconds(5) : .seconds(1)) } catch { throw .cancelled }
            let answer: WsModel.FsLocalJob?
            do {
                answer = try await queries.transport.send(Ws.Fs.Local.Job.Get.self, payload: .init(vaultID: vaultID)).job
            } catch {
                if case .cancelled = error { throw error }
                guard error.isPassing else { throw error }
                continue
            }
            guard let answer, answer.id == begun.id else { return .init(path: path, error: Self.gone) }
            latest = answer
            job = ServerSpaceJob(answer)
        }
        return .init(path: path, keep: latest.keep, free: latest.free, error: latest.error)
    }

    // MARK: Store in the cloud

    /// Stores each item in the cloud, for the ones the plan asks about. The server takes the files away by itself, later.
    /// The server's sentence when it refuses one.
    public static func storeInCloud(_ plan: ServerCloudPlan, vaultID: Int64, on queries: NodeQueries) async -> String? {
        defer { queries.refreshServerSpace() }
        do throws(WsError) {
            for step in plan.steps {
                _ = try await queries.transport.send(Ws.Fs.Store.Set.self, payload: .init(
                    vaultID: vaultID, path: step.path, where: .cloud, apply: .value(true),
                    archivedOk: step.isArchived ? .value(true) : nil))
            }
            return nil
        } catch {
            return ServerSpaceRefusal.text(error)
        }
    }

    // MARK: Stop keeping

    /// Takes back "keep" for each item. Deletes nothing; the server's sentence when it refuses one.
    public static func stopKeeping(_ plan: ServerStopKeepingPlan, vaultID: Int64, on queries: NodeQueries) async -> String? {
        defer { queries.refreshServerSpace() }
        do throws(WsError) {
            for step in plan.steps {
                var kept = true
                if step.clears {
                    kept = try await queries.transport.send(Ws.Fs.Keep.Clear.self,
                                                            payload: .init(vaultID: vaultID, path: step.path)).view.kept
                }
                // Something above keeps it: only a setting of its own lets this one go.
                if kept {
                    _ = try await queries.transport.send(
                        Ws.Fs.Keep.Set.self, payload: .init(vaultID: vaultID, path: step.path, keep: .value(false), apply: .value(true)))
                }
            }
            return nil
        } catch {
            return ServerSpaceRefusal.text(error)
        }
    }
}

extension WsError {
    /// The connection failed, not the request: asking again may work.
    fileprivate var isPassing: Bool {
        switch self {
        case .timeout, .disconnected, .unauthorized: true
        default: false
        }
    }
}

extension NodeQueries {
    /// After something changed what is on the server's disk: the listings, the details and the vault's figures.
    public func refreshServerSpace() {
        for prefix in ["fs.dir", "fs.list", "fs.metadata", "fs.local", "fs.keep", "storage.vault"] { invalidate(prefix: prefix) }
    }
}
