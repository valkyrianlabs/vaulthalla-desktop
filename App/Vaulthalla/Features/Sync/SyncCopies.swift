import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Every copy of every vault: how much of the vault it holds, what says so, and what it lacks.
struct SyncCopiesPanel: View {
    var node: Node
    var feed: SyncFeed
    var now: Date

    var body: some View {
        Panel(title: "Copies", subtitle: "How complete each vault is at every provider. Looking costs no request to one.") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(feed.ordered, id: \.vaultID) { vault in
                    VaultCopies(node: node, vault: vault, clock: feed.clock, now: now)
                }
                HStack(spacing: 20) {
                    key("The provider confirms it")
                    key("Only the server's records say so", hatched: true)
                }
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .padding(.top, 12)
            }
        }
    }

    private func key(_ label: String, hatched: Bool = false) -> some View {
        HStack(spacing: 7) {
            SyncFill(color: StatusTone.ok.color, hatched: hatched).frame(width: 20, height: 7).clipShape(Capsule())
            Text(label)
        }
    }
}

private struct VaultCopies: View {
    var node: Node
    var vault: WsModel.SyncVaultProgress
    var clock: ServerClock
    var now: Date

    @Environment(NodeQueries.self) private var queries

    var body: some View {
        let query = queries.query(Ws.Sync.Parity.Get.self, .init(vaultID: vault.vaultID))
        let moving = vault.remotes.contains { $0.round != nil }
        Group {
            Divider().overlay(Color.line)
            switch query.state {
            case .idle, .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(vault.vaultName).foregroundStyle(.fgSubtle)
                }
                .padding(.vertical, 14)
            case .failed(let error):
                VStack(alignment: .leading, spacing: 4) {
                    Text(vault.vaultName).fontWeight(.semibold).foregroundStyle(.fg)
                    InlineProblem(error: error, subject: "its copies")
                }
                .padding(.vertical, 14)
            case .loaded(let parity, _):
                ForEach(Array(parity.remotes.enumerated()), id: \.element.remoteID) { index, copy in
                    if index > 0 { Divider().overlay(Color.line) }
                    SyncCopyRow(vault: vault, copy: copy, live: vault.remotes.first { $0.remoteID == copy.remoteID },
                                namesHidden: parity.namesHidden, clock: clock, now: now)
                }
            }
        }
        // Faster while something moves; ``SyncFeed`` asks again when a round ends.
        .task(id: moving) { await query.observe(polling: .seconds(moving ? 10 : 60)) }
    }
}

struct SyncCopyRow: View {
    var vault: WsModel.SyncVaultProgress
    var copy: SyncCopy
    var live: SyncRemote?
    var namesHidden: Bool
    var clock: ServerClock
    var now: Date

    @State private var showsMissing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AdaptiveColumns(weights: [1.15, 1.5, 0.85], minColumnWidth: 130, spacing: 22) {
                VStack(alignment: .leading, spacing: 2) {
                    (Text(vault.vaultName).fontWeight(.semibold).foregroundStyle(.fg)
                        + Text(" to \(copy.title)").foregroundStyle(.fgMuted))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(copy.lastFullSyncText(now: now)).font(.secondaryText).foregroundStyle(.fgSubtle)
                    if let text = liveText { Text(text).font(.secondaryText).foregroundStyle(.fgSubtle).monospacedDigit() }
                }
                VStack(alignment: .leading, spacing: 7) {
                    SyncBar(parts: [.init(copy.confirmedFraction, StatusTone.ok.color),
                                    .init(copy.fraction - copy.confirmedFraction, StatusTone.ok.color, hatched: true)], height: 7)
                        .padding(.top, 6)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(copy.evidence(now: now), id: \.self) { line in
                            Text(line).font(.secondaryText).foregroundStyle(.fgMuted).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(copy.filesText).foregroundStyle(.fg)
                    Text(copy.amountText)
                        .font(.secondaryText)
                        .foregroundStyle(copy.isComplete ? StatusTone.ok.color : Color.fgMuted)
                }
                .monospacedDigit()
            }
            if !copy.missing.isEmpty {
                FlowLayout(spacing: 7, lineSpacing: 7) {
                    ForEach(copy.missing, id: \.reason) { missing in
                        let reason = SyncMissingReason(missing.reason)
                        SyncReasonChip(text: "\(missing.files.formatted()) \(reason.label)", weight: reason.weight)
                            .help(SyncText.size(missing.bytes))
                    }
                    if !namesHidden {
                        Button(showsMissing ? "Hide the List" : "Show Which") { withAnimation(Motion.move()) { showsMissing.toggle() } }
                            .buttonStyle(.link)
                            .font(.bodyText)
                    }
                }
            }
            if showsMissing, !copy.missing.isEmpty { SyncMissingFiles(vaultID: vault.vaultID, remoteID: copy.remoteID) }
        }
        .font(.bodyText)
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Copy of \(vault.vaultName) at \(copy.title)")
    }

    private var liveText: String? {
        guard let live else { return nil }
        if live.round != nil { return "Syncing now" }
        return live.running != nil ? "Comparing with the bucket now" : live.nextText(clock: clock, now: now)
    }
}

private struct SyncReasonChip: View {
    var text: String
    var weight: SyncMissingReason.Weight

    var body: some View {
        let tone: StatusTone? = switch weight {
        case .bad: .danger
        case .needsSomebody: .warn
        case .comesRight: nil
        }
        HStack(spacing: 5) {
            if let tone { StatusSymbol(tone: tone) }
            Text(text)
        }
        .font(.secondaryText.weight(.medium))
        .foregroundStyle(tone?.color ?? .fgMuted)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(tone?.soft ?? .surface2, in: Capsule())
        .overlay { Capsule().strokeBorder(tone?.line ?? .line, lineWidth: 1) }
    }
}

/// The files a copy lacks, page by page (`sync.parity.missing`): what needs somebody first.
private struct SyncMissingFiles: View {
    var vaultID: Int64
    var remoteID: Int64

    private static let page: Int64 = 100

    @Environment(NodeQueries.self) private var queries
    @State private var limit = Self.page

    var body: some View {
        let query = queries.query(Ws.Sync.Parity.Missing.self,
                                  .init(vaultID: vaultID, remoteID: .value(remoteID), limit: .value(limit)))
        VStack(alignment: .leading, spacing: 0) {
            switch query.state {
            case .idle, .loading: ProgressView().controlSize(.small).padding(12)
            case .failed(let error): InlineProblem(error: error, subject: "the list").padding(12)
            case .loaded(let value, _):
                if value.files.isEmpty {
                    Text("None that this account can see.").foregroundStyle(.fgSubtle).padding(12)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(value.files, id: \.fileID) { row($0) }
                        }
                    }
                    .frame(maxHeight: 280)
                    .fixedSize(horizontal: false, vertical: value.files.count < 6)
                    if Int64(value.files.count) < value.total {
                        Divider().overlay(Color.line)
                        HStack {
                            Text("\(value.files.count.formatted()) of \(value.total.formatted())").foregroundStyle(.fgSubtle)
                            Spacer(minLength: 0)
                            // The node answers 500 at most.
                            if limit < 500 { Button("Show More") { limit = min(500, limit + 200) }.buttonStyle(.link) }
                        }
                        .font(.secondaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(Color.line) }
        .observing(query, polling: .seconds(15))
    }

    private func row(_ file: WsModel.SyncMissingPage.File) -> some View {
        let reason = SyncMissingReason(file.reason)
        return VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(file.path).foregroundStyle(.fg).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer(minLength: 0)
                Text(SyncText.size(file.bytes)).font(.secondaryText).foregroundStyle(.fgSubtle).monospacedDigit()
            }
            Text(file.error.map { "\(reason.label): \($0)" } ?? reason.label)
                .font(.secondaryText)
                .foregroundStyle(reason.weight == .bad ? StatusTone.danger.color
                    : reason.weight == .needsSomebody ? StatusTone.warn.color : .fgSubtle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}
