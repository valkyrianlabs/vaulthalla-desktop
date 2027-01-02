public import Foundation
public import VHContract
import VHCore

/// What a vault's page looks at, a row each: the worst thing there is to say about it, its state and the figure its
/// sparkline shows. Severities are the server's (`stats.vault.*`); this only sorts them and puts them in words, the web
/// console's (`web/src/features/vaults/sync/status.ts`, `web/src/features/vaults/overview/`).
public enum VaultCheck: String, Sendable, Hashable, CaseIterable, Identifiable {
    case sync, storage, activity, protection, shares, cost

    public var id: Self { self }

    public var title: String {
        switch self {
        case .sync: "Sync"
        case .storage: "Storage"
        case .activity: "Activity"
        case .protection: "Protection and recovery"
        case .shares: "Share links"
        case .cost: "Cost"
        }
    }

    var isPlural: Bool { self == .protection || self == .shares }

    /// The recorded series of its figure, where the server keeps one.
    public var trendKey: String? {
        switch self {
        case .sync: "sync_bytes_24h"
        case .storage: "capacity_logical_size"
        case .activity: "activity_mutations_24h"
        case .protection, .shares, .cost: nil
        }
    }

    /// The row a finding about the vault belongs to; nil where no row is about it.
    public init?(_ check: HealthCheck?) {
        switch check {
        case .sync: self = .sync
        case .storage, .filesystem: self = .storage
        case .operations: self = .activity
        case .cost: self = .cost
        case .runtime, .database, nil: return nil
        }
    }
}

/// One reading as a page takes it. What the viewer's role may not see, and what the server doesn't have, is no error:
/// the page is shown without it.
public enum VaultReading<Value: Sendable & Hashable>: Sendable, Hashable {
    case loading
    case value(Value)
    /// The server has nothing recorded yet.
    case none
    /// Not for this role (`denied`), or not in this server.
    case hidden(denied: Bool)
    /// It didn't answer, in its words.
    case failed(String)

    public var value: Value? { if case .value(let value) = self { value } else { nil } }
    var isLoading: Bool { self == .loading }
    var isHidden: Bool { if case .hidden = self { true } else { false } }
    var failure: String? { if case .failed(let text) = self { text } else { nil } }
}

/// Whether a vault's key is backed up, as Recovery Keys tells it.
public struct VaultKeyStanding: Sendable, Hashable {
    public var state: HealthState
    /// "Key backed up"
    public var fact: String
    /// The whole of it, where there is more to say.
    public var detail: String?

    public init(state: HealthState, fact: String, detail: String? = nil) {
        self.state = state
        self.fact = fact
        self.detail = detail
    }

    /// The server's own record of a backup, for when Recovery Keys hasn't read the vault.
    public init(_ plan: WsModel.VaultRemovalPlan) {
        self = plan.keyExported ? .init(state: .healthy, fact: "Key backed up")
            : .init(state: .warning, fact: "No backup of its key is on record",
                    detail: "The server has no record of a backup of this vault's key. If the server loses the key, nobody can read its files.")
    }
}

/// Everything a vault's page is made of, as far as it has been read.
public struct VaultReadings: Sendable, Hashable {
    public var base: VaultReading<WsModel.VaultStat> = .loading
    public var sync: VaultReading<WsModel.VaultSyncHealth> = .loading
    public var storage: VaultReading<WsModel.StorageVaultBackendStats> = .loading
    public var activity: VaultReading<WsModel.VaultActivity> = .loading
    public var operations: VaultReading<WsModel.OperationStats> = .loading
    public var security: VaultReading<WsModel.VaultSecurity> = .loading
    public var recovery: VaultReading<WsModel.RecoveryStatus> = .loading
    public var key: VaultReading<VaultKeyStanding> = .loading
    public var shares: VaultReading<WsModel.VaultShareStats> = .loading
    public var pricing: VaultReading<WsModel.PriceBudgetDashboardStats> = .loading

    public init() {}

    /// Nothing of it is for this viewer.
    var isDenied: Bool {
        [base.isHidden, sync.isHidden, storage.isHidden, activity.isHidden, operations.isHidden, security.isHidden, recovery.isHidden,
         key.isHidden, shares.isHidden, pricing.isHidden].allSatisfy(\.self)
    }
}

/// One reason a row is in its state, and what may help.
public struct VaultReason: Sendable, Hashable, Identifiable {
    /// A place that can do something about it.
    public enum Place: Sendable, Hashable {
        case conflicts, settings, syncSettings, storageSettings, syncPage, recoveryKeys, shares, cost
    }

    public var text: String
    public var advice: String?
    public var place: Place?
    public var id: String { text }

    public init(_ text: String, advice: String? = nil, place: Place? = nil) {
        self.text = text
        self.advice = advice
        self.place = place
    }
}

public struct VaultCheckRow: Sendable, Hashable, Identifiable {
    public var check: VaultCheck
    /// nil while loading.
    public var state: HealthState?
    /// The one thing most worth knowing.
    public var fact: String
    /// What the sparkline shows, as a value.
    public var figure: String?
    /// Why it isn't simply fine, the worst first.
    public var reasons: [VaultReason]
    /// The server didn't answer for it, so it can be asked again.
    public var hasFailed = false

    public var id: VaultCheck { check }

    public init(check: VaultCheck, state: HealthState?, fact: String = "", figure: String? = nil, reasons: [VaultReason] = [],
                hasFailed: Bool = false) {
        self.check = check
        self.state = state
        self.fact = fact
        self.figure = figure
        self.reasons = reasons
        self.hasFailed = hasFailed
    }
}

/// A vault's page in words: how it is, and a row for each thing that makes it so.
public struct VaultHealth: Sendable, Hashable {
    /// The vault, as far as its health depends on it.
    public struct Subject: Sendable, Hashable {
        public var id: Int64
        public var hasBucket: Bool
        public var isActive: Bool
        public var quota: Int64

        public init(id: Int64, hasBucket: Bool, isActive: Bool, quota: Int64) {
            self.id = id
            self.hasBucket = hasBucket
            self.isActive = isActive
            self.quota = quota
        }

        public init(_ vault: WsModel.Vault) {
            self.init(id: vault.id, hasBucket: vault.type == WsModel.Vault.TypeValue.s3, isActive: vault.isActive, quota: vault.quota)
        }
    }

    /// nil until there is something true to say.
    public var headline: HealthHeadline?
    public var rows: [VaultCheckRow]
    /// This role may see none of it.
    public var isDenied: Bool

    public func row(_ check: VaultCheck) -> VaultCheckRow? { rows.first { $0.check == check } }

    /// `reachable: false`: the last readings stand, but nothing is known about the state now.
    public init(_ subject: Subject, _ readings: VaultReadings, findings: HealthFindings? = nil, syncing: String? = nil,
                reachable: Bool = true, isConnecting: Bool = false, updatedAt: Date? = nil, words: VaultWords = .init()) {
        let about = findings?.findings ?? []
        let found = Dictionary(grouping: about) { VaultCheck($0.check) }
        let rows = readings.isDenied ? [] : VaultCheck.allCases.compactMap { check -> VaultCheckRow? in
            guard var row = words.row(check, subject, readings, syncing: syncing) else { return nil }
            let own = found[check] ?? []
            if let state = row.state {
                row.state = HealthState.worst([state] + own.map(\.healthState)) ?? state
                // A finding says what the row's own reading doesn't.
                if row.reasons.isEmpty, state != .warning, state != .critical, let first = own.first { row.fact = first.message }
            }
            if !reachable {
                if row.state == nil { row.fact = "Not read yet" }
                row.state = .unknown
            }
            row.fact = Self.line(row.fact)
            return row
        }
        self.rows = rows
        isDenied = readings.isDenied
        guard reachable else {
            headline = .unreachable(last: updatedAt, isConnecting: isConnecting, now: words.now)
            return
        }
        headline = Self.headline(subject, rows, about, found)
    }

    /// A row is no sentence: one that came from a sentence loses its stop.
    private static func line(_ fact: String) -> String {
        fact.hasSuffix(".") && !fact.dropLast().contains(". ") ? String(fact.dropLast()) : fact
    }

    private static func headline(_ subject: Subject, _ rows: [VaultCheckRow], _ findings: [HealthFindings.Finding],
                                 _ found: [VaultCheck?: [HealthFindings.Finding]]) -> HealthHeadline? {
        func isTrouble(_ state: HealthState?) -> Bool { state == .critical || state == .warning }
        let troubled = rows.filter { isTrouble($0.state) }
        let active = findings.filter { $0.state == .active }
        // A row whose trouble somebody has already seen is no news; one without a finding is.
        let unnamed = troubled.filter { found[$0.check]?.isEmpty != false }
        let fresh = active.count + unnamed.count
        if fresh > 0 {
            let worst = HealthState.worst(active.map(\.healthState) + unnamed.compactMap(\.state)) ?? .warning
            if fresh == 1, let check = unnamed.first?.check ?? VaultCheck(active.first?.check), let row = rows.first(where: { $0.check == check }) {
                return .init(state: worst, title: "\(check.title) need\(check.isPlural ? "" : "s") attention", detail: unnamed.isEmpty ? nil : row.fact)
            }
            return .init(state: worst, title: "\(fresh.formatted()) thing\(fresh == 1 ? " needs" : "s need") attention")
        }
        guard !rows.isEmpty, !rows.contains(where: { $0.state == nil }) else { return nil }
        if !subject.isActive { return .init(state: .idle, title: "This vault is inactive") }
        if let worst = HealthState.worst(findings.map(\.healthState)) {
            let seen = findings.filter { $0.state == .acknowledged }.count
            return .init(state: worst, title: "Nothing new",
                         detail: seen > 0 ? "\(HealthCheckRow.count(Int64(seen), "problem")) still open, already seen"
                             : "\(findings.count.formatted()) silenced, still open")
        }
        let unknown = rows.filter { $0.state == .unknown }
        if unknown.count == rows.count { return .init(state: .unknown, title: "Nothing is known about this vault yet") }
        if !unknown.isEmpty {
            return .init(state: .unknown, title: "\(HealthCheckRow.count(Int64(unknown.count), "check")) can’t report",
                         detail: "The others found nothing wrong")
        }
        return .init(state: .healthy, title: "All is well")
    }
}

extension HealthFindings {
    /// What the server found about one vault: those whose subjects name it, each saying what it says about this one.
    public func about(vault id: Int64) -> HealthFindings {
        var own = self
        own.findings = findings.compactMap { finding in
            guard let subject = finding.why.subjects.first(where: { $0.vaultID == id }) else { return nil }
            var finding = finding
            if finding.why.subjects.count > 1, let detail = subject.detail, !detail.isEmpty { finding.message = detail }
            return finding
        }
        own.silences = []
        return own
    }
}

extension WsModel.RecoveryStatus {
    /// "Local snapshots"
    public var modeText: String {
        switch mode {
        case Mode.off: "Off"
        case Mode.localSnapshots: "Local snapshots"
        case Mode.providerVersioning: "Provider versioning"
        default: mode.prefix(1).uppercased() + mode.dropFirst().replacing("_", with: " ")
        }
    }
}
