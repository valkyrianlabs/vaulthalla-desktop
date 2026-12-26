public import VHContract
public import VHTransport

/// What the server says an action would do, asked for before anything is confirmed. Reading it changes nothing and
/// downloads nothing.
public enum ServerSpacePlan: Hashable, Sendable {
    case keep(ServerKeepPlan)
    case stopKeeping(ServerStopKeepingPlan)
    case free(ServerFreePlan)
    /// "Store on Disk": what isn't there has to be downloaded, as for keeping it.
    case disk(ServerKeepPlan)
    case cloud(ServerCloudPlan)

    /// Whether the action takes the server's one job of the vault, which somebody else's may hold.
    public var takesAJob: Bool {
        switch self {
        case .keep(let plan), .disk(let plan): plan.needsDownload
        case .stopKeeping, .cloud: false
        case .free: true
        }
    }

    /// Whether there is something to start, apart from what the person has to type.
    public var canStart: Bool {
        switch self {
        case .keep(let plan), .disk(let plan): plan.fits
        case .stopKeeping: true
        case .cloud(let plan): !plan.isSet
        case .free(let plan): plan.canFree
        }
    }

    /// Asks about each path in turn, so a long selection never floods the server.
    @MainActor public static func load(_ action: ServerSpaceAction, vaultID: Int64, paths: [String],
                                       archivedOk: Bool = false, on queries: NodeQueries) async throws(WsError) -> ServerSpacePlan {
        let transport = queries.transport
        switch action {
        case .keep:
            var reports: [WsModel.FsKeepSet] = []
            for path in paths {
                if Task.isCancelled { throw .cancelled }
                reports.append(try await transport.send(Ws.Fs.Keep.Set.self, payload: .init(vaultID: vaultID, path: path)).report)
            }
            guard let plan = ServerKeepPlan(reports) else { throw .invalid(ServerSpaceAction.nothingChosen) }
            return .keep(plan)
        case .stopKeeping:
            var views: [WsModel.FsKeepView] = []
            for path in paths {
                if Task.isCancelled { throw .cancelled }
                views.append(try await transport.send(Ws.Fs.Keep.Show.self, payload: .init(vaultID: vaultID, path: path)).view)
            }
            return .stopKeeping(ServerStopKeepingPlan(views))
        case .free:
            var reports: [WsModel.FsFree] = []
            for path in paths {
                if Task.isCancelled { throw .cancelled }
                reports.append(try await transport.send(
                    Ws.Fs.Free.self, payload: .init(vaultID: vaultID, path: path, archivedOk: archivedOk ? .value(true) : nil)).report)
            }
            guard let plan = ServerFreePlan(reports, archivedOk: archivedOk) else { throw .invalid(ServerSpaceAction.nothingChosen) }
            return .free(plan)
        case .disk:
            var reports: [WsModel.FsKeepSet] = []
            for path in paths {
                if Task.isCancelled { throw .cancelled }
                let answer = try await transport.send(Ws.Fs.Store.Set.self, payload: .init(vaultID: vaultID, path: path, where: .disk))
                if let report = answer.disk { reports.append(report) }
            }
            guard let plan = ServerKeepPlan(reports) else { throw .invalid(ServerSpaceAction.nothingChosen) }
            return .disk(plan)
        case .cloud:
            var reports: [WsModel.FsStoreInCloud] = []
            for path in paths {
                if Task.isCancelled { throw .cancelled }
                let answer = try await transport.send(Ws.Fs.Store.Set.self, payload: .init(vaultID: vaultID, path: path, where: .cloud))
                if let report = answer.cloud { reports.append(report) }
            }
            guard let plan = ServerCloudPlan(reports) else { throw .invalid(ServerSpaceAction.nothingChosen) }
            return .cloud(plan)
        }
    }
}

extension BucketFetch {
    /// What the server has to download before it can send `items`. A folder is looked up in the server's records (no
    /// bucket is asked). One the server says nothing about counts as nothing, so the download is started as before and
    /// the server decides.
    @MainActor public static func needed(for items: [FileItem], vaultID: Int64, on queries: NodeQueries) async -> ServerSpaceCount {
        var needed = ServerSpaceCount.zero
        for item in items {
            if let bytes = bytes(of: item) {
                needed = needed + .init(files: 1, bytes: bytes)
            } else if item.isDirectory, item.entry.kept != nil, queries.managesServerSpace,
                      let view = try? await queries.transport.send(
                          Ws.Fs.Keep.Show.self, payload: .init(vaultID: vaultID, path: item.path.rawValue)).view {
                needed = needed + .init(files: max(0, view.files.files - view.onDisk.files),
                                        bytes: max(0, view.files.bytes - view.onDisk.bytes))
            }
        }
        return needed
    }
}
