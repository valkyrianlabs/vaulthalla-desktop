public import Foundation
public import VHContract
public import VHTransport

/// Reads what a vault's page shows, while somebody looks at it. The fast ones are asked as often as Health asks its own, the
/// slow ones less often, and one that this role may not read only once.
@MainActor
public struct VaultReader {
    public let queries: NodeQueries
    public let subject: VaultHealth.Subject

    public init(_ queries: NodeQueries, _ subject: VaultHealth.Subject) {
        self.queries = queries
        self.subject = subject
    }

    /// What a page shows is as old as this at most.
    public nonisolated static let fast: Duration = .seconds(15), steady: Duration = .seconds(60), slow: Duration = .seconds(300)

    private var id: Int64 { subject.id }

    private func asks(_ command: WsCommand) -> Bool { queries.supports(command: command) != .no }

    // MARK: Reading

    /// `key`: how Recovery Keys tells it, when that has read the vault.
    public func readings(key: VaultKeyStanding? = nil) -> VaultReadings {
        var readings = VaultReadings()
        readings.base = reading(.statsVault, base) { $0.stats }
        readings.sync = subject.hasBucket ? reading(.statsVaultSync, sync) { $0.stats } : .hidden(denied: false)
        readings.storage = reading(.statsVaultStorage, storage) { answer in answer.stats.vaults.first { $0.vaultID == subject.id } }
        readings.activity = reading(.statsVaultActivity, activity) { $0.stats }
        readings.operations = reading(.statsVaultOperations, operations) { $0.stats }
        readings.security = reading(.statsVaultSecurity, security) { $0.stats }
        readings.shares = reading(.statsVaultShares, shares) { $0.stats }
        readings.pricing = subject.hasBucket ? reading(.statsVaultPricing, pricing) { $0.stats } : .hidden(denied: false)
        readings.recovery = reading(.vaultRecoveryStatus, recovery) { $0.status }
        readings.key = key.map { .value($0) } ?? reading(.storageVaultRemovePlan, plan) { VaultKeyStanding($0.plan) }
        return readings
    }

    private func reading<R: WsRequest, Value>(_ command: WsCommand, _ query: NodeQuery<R>, _ pick: (R.Response) -> Value?)
        -> VaultReading<Value> {
        guard asks(command) else { return .hidden(denied: false) }
        switch query.state {
        case .idle, .loading: return .loading
        case .loaded(let value, _): return pick(value).map { .value($0) } ?? .none
        case .failed(let error):
            if error.isUnknownCommand { return .hidden(denied: false) }
            switch error {
            case .denied, .unauthorized: return .hidden(denied: true)
            default: return .failed(error.message)
            }
        }
    }

    /// What the server found about this vault; nil where it doesn't say.
    public var findings: HealthFindings? { findingsQuery?.value.map { HealthFindings($0).about(vault: id) } }

    /// The last day, for the sparklines.
    public var day: DayTrends? { asks(.statsVaultTrends) ? trends(hours: DayTrends.hours).value?.stats.map(DayTrends.init) : nil }

    /// Whether there are trends for this viewer. What the page already knows decides, so nothing is asked for it.
    public var hasTrends: Bool {
        asks(.statsVaultTrends) && trends(hours: DayTrends.hours).error?.isRefusal != true
    }

    /// A vault without a bucket has no traffic to draw.
    public func hasTrend(_ check: VaultCheck) -> Bool { check != .sync || subject.hasBucket }

    /// Whether what is shown is what the server says now.
    public var isReachable: Bool {
        guard queries.isConnected else { return false }
        return switch base.refreshError ?? base.error {
        case .disconnected, .timeout, .cancelled: false
        default: true
        }
    }

    public var updatedAt: Date? { base.updatedAt ?? activity.updatedAt }

    // MARK: Asking

    /// Keeps it all fresh until the calling task ends (the page's `.task`).
    public func observe() async {
        var tasks = [
            keep(.statsVault, base, Self.steady), keep(.statsVaultStorage, storage, Self.steady),
            keep(.statsVaultActivity, activity, Self.steady), keep(.statsVaultOperations, operations, Self.fast),
            keep(.statsVaultSecurity, security, Self.steady), keep(.statsVaultShares, shares, Self.steady),
            keep(.vaultRecoveryStatus, recovery, Self.slow), keep(.storageVaultRemovePlan, plan, Self.slow),
            keep(.statsVaultTrends, trends(hours: DayTrends.hours), Self.slow),
        ]
        if subject.hasBucket {
            tasks += [keep(.statsVaultSync, sync, Self.fast), keep(.statsVaultPricing, pricing, Self.steady)]
        }
        if let findingsQuery { tasks.append(keep(.healthFindingsList, findingsQuery, Self.fast)) }
        let running = tasks.compactMap(\.self)
        await withTaskCancellationHandler {
            for task in running { await task.value }
        } onCancel: {
            for task in running { task.cancel() }
        }
    }

    /// Asks again what failed.
    public func retry(_ check: VaultCheck) async {
        switch check {
        case .sync: await sync.refresh()
        case .storage:
            await base.refresh()
            await storage.refresh()
        case .activity:
            await activity.refresh()
            await operations.refresh()
        case .protection:
            await security.refresh()
            await recovery.refresh()
            await plan.refresh()
        case .shares: await shares.refresh()
        case .cost: await pricing.refresh()
        }
    }

    private func keep<R: WsRequest>(_ command: WsCommand, _ query: NodeQuery<R>, _ interval: Duration) -> Task<Void, Never>? {
        guard asks(command) else { return nil }
        return Task {
            await query.refreshIfStale()
            guard !Task.isCancelled else { return }
            // Refused once, it would be refused every time. It stays observed, so its answer isn't forgotten.
            await query.observe(polling: query.error?.isRefusal == true ? nil : interval)
        }
    }

    // MARK: The reads

    public func trends(hours: Int64) -> NodeQuery<Ws.Stats.Vault.Trends> {
        queries.query(Ws.Stats.Vault.Trends.self, .init(vaultID: id, windowHours: hours))
    }

    public var base: NodeQuery<Ws.Stats.Vault> { queries.query(Ws.Stats.Vault.self, .init(vaultID: id)) }
    private var sync: NodeQuery<Ws.Stats.Vault.Sync> { queries.query(Ws.Stats.Vault.Sync.self, .init(vaultID: id)) }
    private var storage: NodeQuery<Ws.Stats.Vault.Storage> { queries.query(Ws.Stats.Vault.Storage.self, .init(vaultID: id)) }
    private var activity: NodeQuery<Ws.Stats.Vault.Activity> { queries.query(Ws.Stats.Vault.Activity.self, .init(vaultID: id)) }
    private var operations: NodeQuery<Ws.Stats.Vault.Operations> { queries.query(Ws.Stats.Vault.Operations.self, .init(vaultID: id)) }
    private var security: NodeQuery<Ws.Stats.Vault.Security> { queries.query(Ws.Stats.Vault.Security.self, .init(vaultID: id)) }
    private var shares: NodeQuery<Ws.Stats.Vault.Shares> { queries.query(Ws.Stats.Vault.Shares.self, .init(vaultID: id)) }
    private var pricing: NodeQuery<Ws.Stats.Vault.Pricing> { queries.query(Ws.Stats.Vault.Pricing.self, .init(vaultID: id)) }
    private var recovery: NodeQuery<Ws.Vault.Recovery.Status> { queries.query(Ws.Vault.Recovery.Status.self, .init(vaultID: id)) }
    private var plan: NodeQuery<Ws.Storage.Vault.Remove.Plan> { queries.query(Ws.Storage.Vault.Remove.Plan.self, .init(id: id)) }
    /// For the storage's detail only.
    public var retention: NodeQuery<Ws.Stats.Vault.Retention> { queries.query(Ws.Stats.Vault.Retention.self, .init(vaultID: id)) }
    /// For the protection's detail only: the scheduled backup.
    public var backup: NodeQuery<Ws.Stats.Vault.Recovery> { queries.query(Ws.Stats.Vault.Recovery.self, .init(vaultID: id)) }
    private var findingsQuery: NodeQuery<HealthFindingsRead>? {
        queries.hasHealthFindings ? queries.healthFindings(includeCatalog: true) : nil
    }
}

extension WsError {
    /// Asking again wouldn't change the answer.
    fileprivate var isRefusal: Bool {
        if isUnknownCommand { return true }
        return switch self {
        case .denied, .unauthorized: true
        default: false
        }
    }
}
