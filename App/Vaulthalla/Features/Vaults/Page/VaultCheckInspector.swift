import SwiftUI
import VHContract
import VHCore
import VHNodes

/// One row of a vault's page, beside it: how it stands, why, what may help, its last day and the few figures behind it. The
/// runs lead a sync's.
struct VaultCheckInspector: View {
    var check: VaultCheck
    var vault: WsModel.Vault
    var node: Node
    var reader: VaultReader
    var readings: VaultReadings
    var health: VaultHealth
    /// Opens the vault's settings; `true` to give it its first bucket.
    var onSettings: (VaultSettingsSheet.Tab, Bool) -> Void
    var onClose: () -> Void

    @Environment(AppModel.self) private var model
    @State private var isRetrying = false

    private var queries: NodeQueries { reader.queries }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let row = health.row(check) {
                        lead(row)
                        if check == .sync, reader.subject.hasBucket, queries.hasHealthDrilldown {
                            section("Runs") {
                                SyncRunStrip(vault: vault, queries: queries, clock: model.syncFeed(for: node.id)?.clock ?? .init())
                            }
                        }
                        reasons(row)
                        chart
                        detail
                    } else {
                        Text("There is nothing to show here.").foregroundStyle(.fgMuted)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
            footer
        }
        .font(.bodyText)
    }

    // MARK: Frame

    private var header: some View {
        HStack(spacing: 8) {
            Text("\(check.title) · \(vault.name)")
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Button("Close", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.fgSubtle)
                .keyboardShortcut(.cancelAction)
                .help("Close")
        }
        .padding(.horizontal, 20)
        .frame(height: 46)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.line).frame(height: 1) }
    }

    private func lead(_ row: VaultCheckRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let state = row.state {
                StatusBadge(label: state.word, tone: state.tone)
                RollingText(row.fact)
                    .font(.groupTitle)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                if let advice = first(row)?.advice {
                    Text(advice).foregroundStyle(.fgMuted).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let figure = row.figure { RollingText(figure, color: .fgSubtle) }
            } else {
                Placeholder(width: 80, height: 24)
                Placeholder(width: 220, height: 16)
                Placeholder(width: 140)
            }
        }
    }

    /// The reason the lead already says.
    private func first(_ row: VaultCheckRow) -> VaultReason? { row.reasons.first.flatMap { $0.text.hasPrefix(row.fact) ? $0 : nil } }

    @ViewBuilder
    private func reasons(_ row: VaultCheckRow) -> some View {
        let more = row.reasons.filter { $0 != first(row) }
        if !more.isEmpty {
            section(row.hasFailed ? "The server’s answer" : first(row) == nil ? "Why" : "Also") {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(more) { reason in
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Circle().fill((row.state ?? .unknown).tone.color).frame(width: 5, height: 5).offset(y: -2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(reason.text).foregroundStyle(.fg).textSelection(.enabled)
                                if let advice = reason.advice { Text(advice).foregroundStyle(.fgMuted).textSelection(.enabled) }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if row.hasFailed {
                        Button("Try Again") {
                            isRetrying = true
                            Task {
                                await reader.retry(check)
                                isRetrying = false
                            }
                        }
                        .controlSize(.small)
                        .disabled(isRetrying)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var chart: some View {
        if reader.hasTrend(check), let key = check.trendKey, let day = reader.day, let trend = day.drawable(key) {
            section("Last 24 hours") { TrendChart(series: [trend], window: day.window, height: 110) }
        }
    }

    // MARK: Where to go

    /// The places that can do something about its reasons, then the one it always has.
    @ViewBuilder
    private var footer: some View {
        let asked = (health.row(check)?.reasons ?? []).compactMap(\.place)
        let places = (asked + [home].compactMap(\.self)).reduce(into: [VaultReason.Place]()) { if !$0.contains($1) { $0.append($1) } }
            .filter(leads).prefix(3)
        if !places.isEmpty {
            FlowLayout(spacing: 8) {
                ForEach(Array(places), id: \.self) { place in
                    Button(title(place)) { go(place) }
                        .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 1) }
        }
    }

    private var home: VaultReason.Place? {
        switch check {
        case .sync: reader.subject.hasBucket ? .syncPage : nil
        case .storage: .settings
        case .activity: nil
        case .protection: .recoveryKeys
        case .shares: .shares
        case .cost: .cost
        }
    }

    private func section(of place: VaultReason.Place) -> NodeSection? {
        switch place {
        case .conflicts: .syncConflicts
        case .syncPage: .sync
        case .recoveryKeys: .recoveryKeys
        case .shares: .shares
        case .cost: .cost
        case .settings, .syncSettings, .storageSettings: nil
        }
    }

    private func leads(_ place: VaultReason.Place) -> Bool {
        section(of: place).map { model.sections(for: node).contains($0) } ?? true
    }

    private func title(_ place: VaultReason.Place) -> String {
        switch place {
        case .conflicts: "Open Conflicts"
        case .settings: "Vault Settings…"
        case .syncSettings: "Sync Settings…"
        case .storageSettings: "Storage Settings…"
        case .syncPage, .recoveryKeys, .shares, .cost: "Open \(section(of: place)?.title ?? "")"
        }
    }

    private func go(_ place: VaultReason.Place) {
        switch place {
        case .settings: onSettings(.general, false)
        case .syncSettings: onSettings(.sync, false)
        case .storageSettings: onSettings(.storage, false)
        default: if let section = section(of: place) { model.select(section) }
        }
    }

    // MARK: Figures

    @ViewBuilder
    private var detail: some View {
        switch check {
        case .sync: sync
        case .storage: storage
        case .activity: activity
        case .protection: protection
        case .shares: shares
        case .cost: cost
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SubHeading(title)
            content()
        }
    }

    private func figures(_ items: [(String, String?)]) -> some View {
        DefinitionList(items: items.compactMap { term, value in value.map { (term: term, value: $0) } }, termWidth: 118)
            .monospacedDigit()
    }

    private static let words = VaultWords()

    private func more(_ items: [VaultFigure]?) -> [(String, String?)] { (items ?? []).map { ($0.term, $0.value) } }

    private func moment(_ epoch: Int64?) -> String? {
        epoch.map { FindingWords.moment(Date(timeIntervalSince1970: TimeInterval($0))) }
    }

    @ViewBuilder
    private var sync: some View {
        if !reader.subject.hasBucket {
            if queries.attachesBuckets {
                section("Storage") {
                    VaultFirstBucketSummary(vaultID: vault.id, node: node, queries: queries) { onSettings(.storage, $0) }
                }
            } else {
                Text("There is nothing to sync without a bucket.").foregroundStyle(.fgMuted)
            }
        } else if let sync = readings.sync.value {
            section("Figures") {
                figures([
                    ("Last success", moment(sync.lastSuccessAt) ?? "Never"),
                    ("Interval", sync.syncEnabled ? FindingWords.duration(sync.syncIntervalSeconds) : "Sync is off"),
                    ("Sent", "\(Format.bytes(sync.bytesUp24h)) in 24 hours"),
                    ("Received", "\(Format.bytes(sync.bytesDown24h)) in 24 hours"),
                    ("Conflicts", sync.conflictCountOpen > 0 ? Format.count(sync.conflictCountOpen) : nil),
                ] + more(Self.words.syncFigures(sync)))
            }
        }
        if reader.subject.hasBucket, queries.showsBuckets, vault.hasSeveralBuckets {
            section("Buckets") {
                VaultBucketsSummary(vaultID: vault.id, queries: queries) { onSettings(.storage, false) }
            }
        }
    }

    @ViewBuilder
    private var storage: some View {
        let capacity = readings.base.value?.capacity
        let backend = readings.storage.value
        section("Figures") {
            VaultLookedAt(command: .statsVaultRetention, query: reader.retention, queries: queries) { answer in
                figures([
                    ("Stored", (capacity?.logicalSize ?? backend?.vaultSizeBytes).map(Format.bytes)),
                    ("On disk", capacity.map { Format.bytes($0.physicalSize) }),
                    ("Files", capacity.map { Format.count($0.fileCount) }),
                    ("Folders", capacity.map { Format.count($0.directoryCount) }),
                    ("Largest file", capacity.flatMap { $0.fileCount > 0 ? Format.bytes($0.largestFileSize) : nil }),
                    ("Quota", vault.quota > 0 ? Format.bytes(vault.quota) : "Unlimited"),
                ] + more(backend.map(Self.words.storageFigures)) + more(answer?.stats.map(Self.words.retentionFigures)))
            }
        }
        if let types = capacity?.topFileExtensions.filter({ $0.value > 0 && !$0.key.isEmpty }), !types.isEmpty {
            section("Space by file type") {
                BarList(items: types.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(5).map { type, bytes in
                    BarItem(id: type, label: type.hasPrefix(".") ? type : ".\(type)", value: Double(bytes), display: Format.bytes(bytes))
                })
            }
        }
    }

    @ViewBuilder
    private var activity: some View {
        if let stats = readings.activity.value {
            let kinds = [("Uploads", stats.uploads24h, stats.uploads7d), ("Deletes", stats.deletes24h, stats.deletes7d),
                         ("Moves", stats.moves24h, stats.moves7d), ("Renames", stats.renames24h, stats.renames7d),
                         ("Copies", stats.copies24h, stats.copies7d), ("Restores", stats.restores24h, stats.restores7d)]
                .filter { $0.1 > 0 || $0.2 > 0 }
            if !kinds.isEmpty {
                section("In 24 hours") {
                    figures(kinds.map { ($0.0, "\(Format.count($0.1)) (\(Format.count($0.2)) in 7 days)") } + [
                        ("Added", Format.bytes(stats.bytesAdded24h)), ("Removed", Format.bytes(stats.bytesRemoved24h)),
                    ])
                }
            }
        }
        if let errors = readings.operations.value?.recentOperationErrors, !errors.isEmpty {
            section("Recent errors") {
                list(errors.prefix(3).map { error in
                    (error.path.isEmpty ? error.target : error.path, [Format.words(error.operation), error.error].compactMap(\.self).joined(separator: ": "),
                     moment(error.occurredAt))
                })
            }
        }
        if let stats = readings.activity.value {
            if !stats.recentActivity.isEmpty {
                section("Recent activity") {
                    list(stats.recentActivity.prefix(5).map {
                        ($0.path.isEmpty ? "/" : $0.path, [Format.words($0.action), $0.userName].compactMap(\.self).joined(separator: " · "), moment($0.occurredAt))
                    })
                }
            }
            if !stats.topActiveUsers.isEmpty {
                section("Most active") {
                    figures(stats.topActiveUsers.prefix(3).map {
                        ($0.userName ?? $0.userID.map { "User #\($0)" } ?? "Unknown", "\(Format.count($0.count)) change\($0.count == 1 ? "" : "s")")
                    })
                }
            }
        }
    }

    @ViewBuilder
    private var protection: some View {
        let (security, recovery) = (readings.security.value, readings.recovery.value)
        section("Figures") {
            VaultLookedAt(command: .statsVaultRecovery, query: reader.backup, queries: queries) { backup in
                figures([
                    ("Encryption", security.map { Format.words($0.encryptionStatus) }),
                    ("Key version", security?.currentKeyVersion.map { version in
                        "v\(version)" + (security?.keyAgeDays.map { ", \(FindingWords.duration($0 * 86_400)) old" } ?? "")
                    }),
                ] + more(security.map(Self.words.encryptionFigures)) + [
                    ("Key backup", readings.key.value?.fact),
                    ("Recovery", recovery?.modeText),
                    ("Local versions", recovery.map { $0.localVersioning.enabled ? $0.localVersioning.keepLast.map { "Keep last \($0)" } ?? "On" : "Off" }),
                    ("Snapshots", recovery.map { $0.snapshots.count == 0 ? "None" : "\(Format.count($0.snapshots.count)), \(Format.bytes($0.snapshots.storedBytes))" }),
                ] + more(backup?.stats.map(Self.words.backupFigures)))
            }
        }
        if let detail = readings.key.value?.detail, readings.key.value?.state == .healthy {
            Text(detail).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var shares: some View {
        if let stats = readings.shares.value {
            section("Figures") {
                figures([
                    ("Active", Format.count(stats.activeLinks)),
                    ("Public", Format.count(stats.publicLinks)),
                    ("Verified", Format.count(stats.emailValidatedLinks)),
                    ("Downloads", "\(Format.count(stats.downloads24h)) in 24 hours"),
                    ("Uploads", "\(Format.count(stats.uploads24h)) in 24 hours"),
                    ("Denied", "\(Format.count(stats.deniedAttempts24h)) in 24 hours"),
                ])
            }
            if !stats.topLinksByAccess.isEmpty {
                section("Most opened") {
                    list(stats.topLinksByAccess.prefix(3).map {
                        ($0.label.isEmpty ? $0.rootPath : $0.label, $0.label.isEmpty ? "" : $0.rootPath, "\(Format.count($0.accessCount)) opens")
                    })
                }
            }
        }
    }

    @ViewBuilder
    private var cost: some View {
        if let stats = readings.pricing.value {
            section("This month") {
                figures([
                    ("Spend", CostFormat.money(stats.currentMonthlySpend, stats.currency) ?? CostFormat.notEstimated),
                    ("Projected", CostFormat.money(stats.projectedMonthlySpend, stats.currency)),
                ] + more(Self.words.costFigures(stats)))
            }
        }
    }

    /// What, in quieter words what about it, and when.
    private func list(_ items: [(what: String, about: String, when: String?)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.what).foregroundStyle(.fg).lineLimit(1).truncationMode(.middle).help(item.what)
                        if !item.about.isEmpty { Text(item.about).font(.secondaryText).foregroundStyle(.fgSubtle).lineLimit(2) }
                    }
                    Spacer(minLength: 0)
                    if let when = item.when { Text(when).font(.secondaryText).foregroundStyle(.fgSubtle).monospacedDigit().fixedSize() }
                }
            }
        }
    }
}

/// Figures with an answer in them that is only asked for while they are looked at. Without it they are shown all the same.
private struct VaultLookedAt<R: WsRequest, Content: View>: View {
    var command: WsCommand
    var query: NodeQuery<R>
    var queries: NodeQueries
    @ViewBuilder var content: (R.Response?) -> Content

    var body: some View {
        if queries.supports(command: command) == .no {
            content(nil)
        } else {
            content(query.value).observing(query)
        }
    }
}
