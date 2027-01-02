import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// What a run came to, as it is drawn: a shape, a symbol and a tone, so nothing rests on telling colours apart.
extension SyncRunState {
    var tone: StatusTone {
        switch self {
        case .success: .ok
        case .error, .stalled: .danger
        case .running: .info
        case .cancelled, .pending, .silent, .unknown: .unknown
        }
    }

    var symbol: String {
        switch self {
        case .success: "checkmark"
        case .error: "xmark"
        case .stalled: "pause.fill"
        case .cancelled: "nosign"
        case .running: "arrow.triangle.2.circlepath"
        case .pending: "clock"
        case .silent, .unknown: "questionmark"
        }
    }
}

/// A vault's recorded sync runs (`stats.vault.sync.runs`), a mark for each and the newest on the right. The line below says
/// what the run under the pointer was, a click opens it.
struct SyncRunStrip: View {
    var vault: WsModel.Vault
    var queries: NodeQueries
    var clock: ServerClock

    @State private var history = SyncRunHistory()
    @State private var pointed: Int64?
    @State private var opened: Int64?
    @State private var isLoadingOlder = false
    @State private var olderError: WsError?
    /// The first marks come in along the axis; any later one comes by itself.
    @State private var hasArrived = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let query = queries.query(Ws.Stats.Vault.Sync.Runs.self, SyncRunHistory.request(vault: vault.id))
        let now = Date.now
        VStack(alignment: .leading, spacing: 8) {
            switch query.state {
            case .idle, .loading:
                Placeholder(width: 220, height: 30).frame(height: 46, alignment: .bottom)
            case .failed(let error):
                InlineProblem(error: error, subject: "this vault’s sync runs")
            case .loaded:
                if let shown = history.runs.first(where: { $0.id == pointed ?? opened }) ?? history.runs.first {
                    ScrollViewReader { proxy in
                        VStack(alignment: .leading, spacing: 8) {
                            strip(now: now, shown: shown, proxy: proxy)
                            reading(shown, now: now)
                            footer(proxy)
                        }
                    }
                } else {
                    Text("No run is on record.").foregroundStyle(.fgSubtle)
                }
                Text("Runs are kept up to 30 days. A busy server keeps fewer of those that succeeded.")
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.secondaryText)
        .observing(query, polling: .seconds(30))
        .onChange(of: query.value, initial: true) { _, answer in
            if let answer { history.take(newest: answer.stats) }
        }
        #if DEBUG
        // `-VHDebugRun <id>` opens a run.
        .task {
            let run = Int64(UserDefaults.standard.integer(forKey: "VHDebugRun"))
            guard run > 0 else { return }
            try? await Task.sleep(for: .seconds(2))
            opened = run
        }
        #endif
    }

    private func strip(now: Date, shown: WsModel.SyncRun, proxy: ScrollViewProxy) -> some View {
        let runs = Array(history.runs.reversed())
        return ScrollView(.horizontal) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(runs.enumerated()), id: \.element.id) { index, run in
                    SyncRunMark(run: run, state: run.state(clock: clock, now: now), isShown: run.id == shown.id,
                                label: run.label(clock: clock, now: now)) { opened = run.id }
                        .popsIn(at: index, of: runs.count, isArriving: !hasArrived)
                        .onHover { inside in
                            if inside { pointed = run.id } else if pointed == run.id { pointed = nil }
                        }
                        .popover(isPresented: Binding(get: { opened == run.id }, set: { if !$0, opened == run.id { opened = nil } }),
                                 arrowEdge: .bottom) {
                            SyncRunCard { SyncRunDetails(run: run, bucket: bucket(of: run), clock: clock) }
                        }
                        .id(run.id)
                }
            }
            .padding(.vertical, 2)
            .onAppear { hasArrived = true }
        }
        .defaultScrollAnchor(.trailing)
        // The anchor lets go when the strip gets narrower after it was laid out, as beside a scroll bar that comes late: the newest
        // would stand past the edge. Not while somebody looks at another.
        .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.width } action: { _, _ in
            guard let newest = history.runs.first?.id, pointed == nil, opened == nil, !isFocused else { return }
            Task { proxy.scrollTo(newest, anchor: .trailing) }
        }
        .scrollIndicators(.never)
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.accentLine, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .onKeyPress(.leftArrow) { move(1, from: shown, proxy) }
        .onKeyPress(.rightArrow) { move(-1, from: shown, proxy) }
        .onKeyPress(.return) {
            opened = shown.id
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sync runs, the newest last")
    }

    /// The run under the pointer, else the newest: always as tall, so that nothing below moves. How much there was to do takes a
    /// second line in a narrow place, which the reason has otherwise; a click shows all of both.
    private func reading(_ run: WsModel.SyncRun, now: Date) -> some View {
        let state = run.state(clock: clock, now: now)
        // A figure stays with its unit: lines break after a comma.
        let amount = run.amountText().split(separator: ", ").map { $0.replacing(" ", with: "\u{A0}") }.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: state.symbol).font(.system(size: 10, weight: .bold)).frame(width: 13)
                Text(state.word).fontWeight(.medium)
                Text(FindingWords.moment(run.started(clock), now: now)).foregroundStyle(.fgMuted).monospacedDigit()
            }
            .foregroundStyle(state.tone.color)
            Text(verbatim: "1\n2\n3").hidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text([run.lengthText(clock: clock, now: now), amount].compactMap(\.self).joined(separator: " · "))
                            .foregroundStyle(.fgMuted)
                            .monospacedDigit()
                            .layoutPriority(1)
                        if let reason = run.reason { Text(reason).foregroundStyle(.fgSubtle) }
                    }
                }
        }
        .accessibilityHidden(true)
    }

    private func footer(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let oldest = history.runs.last {
                    Text("\(history.runs.count.formatted()) \(history.runs.count == 1 ? "run" : "runs") since \(FindingWords.moment(oldest.started(clock)))")
                        .foregroundStyle(.fgMuted)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                if let before = history.nextBefore {
                    Button("Show Older") { Task { await showOlder(before, proxy) } }
                        .buttonStyle(.link)
                        .disabled(isLoadingOlder)
                }
            }
            if let olderError { InlineProblem(error: olderError, subject: "older runs") }
        }
    }

    private func showOlder(_ before: Int64, _ proxy: ScrollViewProxy) async {
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        let query = queries.query(Ws.Stats.Vault.Sync.Runs.self, SyncRunHistory.request(vault: vault.id, before: before))
        await query.refresh()
        olderError = query.error
        guard query.error == nil, let page = query.value?.stats else { return }
        let edge = history.runs.last?.id
        history.take(older: page)
        // The older ones come in on the left: show them, with the last one seen at the right.
        await Task.yield()
        if let edge { proxy.scrollTo(edge, anchor: .trailing) }
    }

    private func move(_ step: Int, from shown: WsModel.SyncRun, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let at = history.runs.firstIndex(where: { $0.id == shown.id }), history.runs.indices.contains(at + step) else { return .ignored }
        let next = history.runs[at + step].id
        pointed = next
        proxy.scrollTo(next)
        return .handled
    }

    /// Which of several buckets it was about.
    private func bucket(of run: WsModel.SyncRun) -> String? {
        guard vault.hasSeveralBuckets else { return nil }
        return vault.remotes?.first { $0.id == run.remoteID }?.bucket
    }
}

/// One run as a mark. What went wrong stands taller than what went well, and what has no end is dashed.
private struct SyncRunMark: View {
    var run: WsModel.SyncRun
    var state: SyncRunState
    var isShown: Bool
    var label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Spacer(minLength: 0)
                shape.frame(width: 7)
                Image(systemName: state.symbol).font(.system(size: 8, weight: .bold)).frame(height: 10)
            }
            .foregroundStyle(state.tone.color)
            .padding(.bottom, 2)
            .frame(width: 14, height: 46)
            .background(isShown ? Color.surface3 : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The strip takes the focus and its arrows go from run to run.
        .focusable(false)
        .accessibilityLabel(label)
    }

    @ViewBuilder private var shape: some View {
        let box = RoundedRectangle(cornerRadius: 2, style: .continuous)
        let dashed = StrokeStyle(lineWidth: 1, dash: [2, 2])
        switch state {
        case .success: box.opacity(0.7).frame(height: 11)
        case .error: box.frame(height: 26)
        case .stalled:
            VStack(spacing: 4) { box; box }.frame(height: 26)
        case .cancelled: box.strokeBorder(lineWidth: 1).frame(height: 17)
        case .running: box.strokeBorder(style: dashed).frame(height: 17)
        case .pending: box.strokeBorder(style: dashed).frame(height: 11)
        case .silent, .unknown: box.strokeBorder(style: dashed).frame(height: 26)
        }
    }
}

// MARK: - One run

/// The frame of a run in a popover.
struct SyncRunCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .font(.secondaryText)
            .frame(width: 300, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .background(Color.canvasRaised)
    }
}

/// Everything about one run: when, how long, how much, and why it ended as it did.
struct SyncRunDetails: View {
    var run: WsModel.SyncRun
    /// Which of a vault's several buckets; nil for its only one.
    var bucket: String?
    var clock: ServerClock

    var body: some View {
        let now = Date.now
        let state = run.state(clock: clock, now: now)
        HStack {
            Text("Sync run").font(.bodyText.weight(.semibold)).foregroundStyle(.fg)
            Spacer()
            HStack(spacing: 5) {
                Image(systemName: state.symbol).font(.system(size: 10, weight: .bold))
                Text(state.word)
            }
            .fontWeight(.medium)
            .foregroundStyle(state.tone.color)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(state.tone.soft, in: Capsule())
            .overlay { Capsule().strokeBorder(state.tone.line, lineWidth: 1) }
            .accessibilityElement(children: .combine)
        }
        if let reason = run.reason {
            Text(reason)
                .foregroundStyle(.fg)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        if state == .silent {
            Text("This run never said that it ended. The server most likely stopped in the middle of it.")
                .foregroundStyle(.fgMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        DefinitionList(items: items(state, now: now), termWidth: 116)
    }

    private func items(_ state: SyncRunState, now: Date) -> [(term: String, value: String)] {
        var items = [(term: "Started", value: FindingWords.moment(run.started(clock), now: now)), ("Trigger", run.triggerText)]
        if state == .silent {
            items.append(("Last sign of life", FindingWords.moment(run.lastSign(clock), now: now)))
        } else if let length = run.lengthText(clock: clock, now: now) { items.append(("Duration", length)) }
        if let bucket { items.append(("Bucket", bucket)) }
        items.append(("Operations", run.numOpsTotal.formatted() + (run.numFailedOps > 0 ? ", \(run.numFailedOps.formatted()) failed" : "")))
        items.append(("Sent", Format.bytes(run.bytesUp)))
        items.append(("Received", Format.bytes(run.bytesDown)))
        if run.numConflicts > 0 { items.append(("Conflicts", run.numConflicts.formatted())) }
        if let code = run.errorCode, !code.isEmpty, code != run.reason { items.append(("Error code", code)) }
        return items
    }
}

/// A run something else names, asked for by itself.
struct NamedSyncRun: View {
    var reference: SyncRunReference
    var queries: NodeQueries
    var clock: ServerClock
    var openVault: () -> Void

    var body: some View {
        let query = queries.query(Ws.Stats.Vault.Sync.Runs.self, SyncRunHistory.request(reference))
        SyncRunCard {
            Text(reference.vaultName).foregroundStyle(.fgMuted)
            switch query.state {
            case .idle, .loading:
                ForEach([200, 240, 160], id: \.self) { Placeholder(width: $0) }
            case .failed(let error):
                InlineProblem(error: error, subject: "this sync run")
            case .loaded(let answer, _):
                if let run = answer.stats.runs.first(where: { $0.id == reference.runID }) {
                    SyncRunDetails(run: run, clock: clock)
                } else {
                    Text("This run is no longer on record. Runs are kept up to 30 days, and a busy server keeps fewer of those that succeeded.")
                        .foregroundStyle(.fgMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button("Open the Vault", action: openVault).controlSize(.small)
        }
        .observing(query)
    }
}
