import SwiftUI
import VHContract
import VHCore
import VHNodes

/// What the node's sync is doing, live, and how complete each vault's copy at every provider is (the server's
/// design/sync/progress.md). Rounds come by push (``SyncFeed``); the copies are asked for (`sync.parity.get`), which costs
/// no request to a provider: the node answers from its own records and says which of them the provider confirms.
struct SyncView: View {
    var node: Node

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.liveQueries(for: node), let feed = model.syncFeed(for: node.id) {
            SyncScreen(node: node, feed: feed)
                .environment(queries)
        } else {
            PlaceholderSection(node: node, section: .sync)
        }
    }
}

private struct SyncScreen: View {
    var node: Node
    var feed: SyncFeed

    var body: some View {
        NodePage(node: node, section: .sync, subtitle: subtitle) {
            // Countdowns (a retry, the next round) tick by the second while the page is open.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let now = context.date
                VStack(alignment: .leading, spacing: Theme.stackSpacing) {
                    OutsideChangesPanel(node: node, now: now)
                    if !feed.hasAnswered {
                        if let error = feed.error {
                            ProblemPanel(problem: QueryProblem(error), node: node, subject: "sync progress") {
                                Task { await feed.refresh() }
                            }
                        } else {
                            LoadingPanel(subject: "sync progress")
                        }
                    } else if feed.vaults.isEmpty {
                        Panel {
                            EmptyState("Nothing syncs here", systemImage: "arrow.triangle.2.circlepath",
                                       message: "Vaults with a bucket show up here: their uploads as they run, and how complete each copy is.")
                        }
                    } else {
                        ForEach(feed.running) { SyncRoundPanel(entry: $0, clock: feed.clock, now: now) }
                        ForEach(feed.failed) { SyncFailedPanel(entry: $0, clock: feed.clock, now: now) }
                        SyncCopiesPanel(node: node, feed: feed, now: now)
                    }
                }
            }
        }
        .task(id: ObjectIdentifier(feed)) { await feed.observe() }
    }

    private var subtitle: String {
        guard feed.hasAnswered, !feed.vaults.isEmpty else { return NodeSection.sync.summary }
        let running = Set(feed.running.map(\.vaultID)).count
        if running > 0 { return running == 1 ? "One vault is syncing." : "\(running) vaults are syncing." }
        return feed.failed.isEmpty ? "Nothing is being sent right now."
            : "Some files could not be sent. They go again in the next round."
    }
}

// MARK: - A running round

struct SyncRoundPanel: View {
    var entry: SyncFeed.Entry
    var clock: ServerClock
    var now: Date

    private var round: SyncRound { entry.round }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    (Text(entry.vaultName).foregroundStyle(.fg)
                        + Text(" to \(entry.remote.title)").foregroundStyle(.fgSubtle).fontWeight(.regular))
                        .font(.groupTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    let stuck = round.isStuck(clock: clock, now: now)
                    StatusBadge(label: stuck ? "Nothing is moving" : round.stateText,
                                tone: stuck || round.isRetrying ? .warn : .info, pulse: !stuck)
                }
                figures
                VStack(alignment: .leading, spacing: 9) {
                    SyncBar(parts: [.init(round.doneFraction, .accentFill),
                                    .init(round.fraction - round.doneFraction, .accentFill.opacity(0.45))], height: 10)
                    if let why = round.slowEndText {
                        Text(why)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                files
                footer
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sync of \(entry.vaultName) to \(entry.remote.title)")
    }

    private var figures: some View {
        FlowLayout(spacing: 28, lineSpacing: 10) {
            HStack(alignment: .lastTextBaseline, spacing: 18) {
                HStack(alignment: .lastTextBaseline, spacing: 2) {
                    Text(verbatim: String(round.percentText.dropLast()))
                        .font(.system(size: 50, weight: .semibold))
                        .tracking(-1.5)
                        .foregroundStyle(.fg)
                        .contentTransition(Motion.isReduced ? .identity : .numericText())
                    Text("%")
                        .font(.groupTitle.weight(.medium))
                        .foregroundStyle(.fgSubtle)
                }
                VStack(alignment: .leading, spacing: 1) {
                    if let amount = round.amountText { Text(amount).fontWeight(.medium).foregroundStyle(.fg) }
                    Text(round.filesText).foregroundStyle(.fgSubtle)
                }
            }
            .accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: 1) {
                Text(round.timeLeftText ?? (round.active.isEmpty && round.activeHidden == 0 ? "Nothing is moving" : "Measuring the speed"))
                    .font(.groupTitle)
                    .foregroundStyle(.fg)
                Text(round.bytesPerSecond.map { "\(SyncText.speed($0)) now" } ?? "No data in the last half minute")
                    .foregroundStyle(.fgSubtle)
            }
            .accessibilityElement(children: .combine)
        }
        .monospacedDigit()
    }

    @ViewBuilder
    private var files: some View {
        let fresh = round.failed.files > 0
        let failures = fresh ? round.failures : entry.remote.last?.failures ?? []
        if !round.active.isEmpty || round.activeHidden > 0 || !failures.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(round.active.enumerated()), id: \.offset) { _, file in
                    Divider().overlay(Color.line)
                    MovingFileRow(file: file, clock: clock, now: now)
                }
                if round.activeHidden > 0 {
                    Divider().overlay(Color.line)
                    Text("\(BucketText.files(round.activeHidden)) moving that this account can't see")
                        .foregroundStyle(.fgSubtle)
                        .padding(.vertical, 9)
                }
                ForEach(Array(failures.enumerated()), id: \.offset) { _, file in
                    Divider().overlay(Color.line)
                    FailedFileRow(file: file, clock: clock, isEarlier: !fresh)
                }
            }
            .font(.bodyText)
        }
    }

    private var footer: some View {
        SyncFooter {
            if round.waiting.files > 0 {
                Text("\(Text(BucketText.files(round.waiting.files)).fontWeight(.semibold).foregroundStyle(.fg)) waiting, \(SyncText.size(round.waiting.bytes))")
            }
            if round.failed.files > 0 {
                Text("\(Text("\(round.failed.files.formatted()) failed").fontWeight(.semibold).foregroundStyle(StatusTone.danger.color)) so far")
            }
            if round.removals > 0, round.total.files > 0 {
                Text("\(round.removalsDone.formatted()) of \(round.removals.formatted()) deletions")
            }
            Text("Started \(clock.date(round.startedAt).formatted(date: .omitted, time: .shortened))")
            Text(entry.remote.nextText(clock: clock, now: now))
        }
    }
}

private struct MovingFileRow: View {
    var file: SyncMovingFile
    var clock: ServerClock
    var now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    // One minimum for both: the row shares its width evenly, and a name that needs more than its half
                    // would make the page wider than the window.
                    name.frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
                    bar.frame(minWidth: 150, maxWidth: 260)
                    figures.frame(width: 240, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 6) {
                    name
                    bar
                    figures
                }
            }
            if file.isFetching {
                Text("Fetched from another copy first: it is not on the server.")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
            }
            if let retry = file.retryText(clock: clock, now: now) {
                Text(retry)
                    .font(.secondaryText)
                    .toned(.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(Int(file.fraction * 100)) percent")
    }

    private var name: some View {
        Text(file.name)
            .foregroundStyle(.fg)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(file.path)
    }

    private var bar: some View { SyncBar(parts: [.init(file.fraction, .accentFill)], height: 4) }

    private var figures: some View {
        HStack(spacing: 12) {
            Text(file.amountText)
            Text(file.bytesPerSecond.map(SyncText.speed) ?? "")
                .frame(width: 74, alignment: .trailing)
        }
        .foregroundStyle(.fgSubtle)
        .monospacedDigit()
        .lineLimit(1)
    }
}

private struct FailedFileRow: View {
    var file: SyncMovingFile
    var clock: ServerClock
    /// It failed in the round before this one, which takes it up again.
    var isEarlier: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 16) {
                Text(file.name)
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file.path)
                Spacer(minLength: 0)
                Text(isEarlier ? "Failed last round" : "Failed")
                    .toned(.danger)
                if let ended = file.endedAt {
                    Text(clock.date(ended).formatted(date: .omitted, time: .shortened))
                        .foregroundStyle(.fgSubtle)
                        .monospacedDigit()
                }
            }
            Text(reason)
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 9)
    }

    private var reason: String {
        let again = isEarlier ? "Goes again in this round." : "Goes again in the next round."
        guard let error = file.error, !error.isEmpty else { return again }
        return "\(error.hasSuffix(".") ? error : error + ".") \(again)"
    }
}

// MARK: - A round that left files behind

struct SyncFailedPanel: View {
    var entry: SyncFeed.Entry
    var clock: ServerClock
    var now: Date

    var body: some View {
        let round = entry.round
        Panel(title: "\(entry.vaultName) to \(entry.remote.title)", subtitle: "Not everything went in the last round.") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(round.failures.enumerated()), id: \.offset) { index, file in
                    if index > 0 { Divider().overlay(Color.line) }
                    FailedFileRow(file: file, clock: clock, isEarlier: false)
                }
                if Int64(round.failures.count) < round.failed.files {
                    Text("and \((round.failed.files - Int64(round.failures.count)).formatted()) more")
                        .foregroundStyle(.fgSubtle)
                        .padding(.vertical, 9)
                }
                SyncFooter {
                    if let ended = round.endedAt {
                        Text("Ended \(clock.date(ended).formatted(date: .omitted, time: .shortened))")
                    }
                    Text(entry.remote.nextText(clock: clock, now: now))
                }
                .padding(.top, 5)
            }
            .font(.bodyText)
        } actions: {
            StatusBadge(label: "\(round.failed.files.formatted()) failed", tone: .danger)
        }
    }
}

// MARK: - Shared pieces

struct SyncFooter<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider().overlay(Color.line)
            FlowLayout(spacing: 20, lineSpacing: 5) { content }
                .font(.secondaryText)
                .monospacedDigit()
                .foregroundStyle(.fgMuted)
        }
    }
}

/// A bar of one or more parts of the whole width, each in its own fill.
struct SyncBar: View {
    struct Part {
        var fraction: Double
        var color: Color
        /// Striped: known, but not from who should know.
        var hatched: Bool

        init(_ fraction: Double, _ color: Color, hatched: Bool = false) {
            self.fraction = max(0, fraction)
            self.color = color
            self.hatched = hatched
        }
    }

    var parts: [Part]
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    SyncFill(color: part.color, hatched: part.hatched)
                        .frame(width: proxy.size.width * min(1, part.fraction))
                }
            }
            .animation(Motion.progress, value: parts.map(\.fraction))
        }
        .frame(height: height)
        .background(Color.surface3)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

/// One part of a ``SyncBar``: solid, or diagonal stripes.
struct SyncFill: View {
    var color: Color
    var hatched = false

    var body: some View {
        if hatched {
            Stripes().fill(color.opacity(0.75)).background(color.opacity(0.22)).clipped()
        } else {
            Rectangle().fill(color)
        }
    }

    private nonisolated struct Stripes: Shape {
        var width: CGFloat = 2.5

        func path(in rect: CGRect) -> Path {
            var path = Path()
            for x in stride(from: rect.minX - rect.height, to: rect.maxX, by: width * 2) {
                path.move(to: CGPoint(x: x, y: rect.maxY))
                path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
                path.addLine(to: CGPoint(x: x + rect.height + width, y: rect.minY))
                path.addLine(to: CGPoint(x: x + width, y: rect.maxY))
                path.closeSubpath()
            }
            return path
        }
    }
}

extension View {
    /// The sidebar's Sync row says how far the running uploads are.
    func syncBadge(section: NodeSection, node: Node) -> some View { modifier(SyncBadge(isSync: section == .sync, node: node)) }

    /// The Sync row's icon carries the same sign as the menu bar item: a dot while files are on their way, an exclamation
    /// mark when one failed or nothing moves any more.
    func syncSign(section: NodeSection, node: Node) -> some View { modifier(SyncSignMark(isSync: section == .sync, node: node)) }
}

private struct SyncSignMark: ViewModifier {
    var isSync: Bool
    var node: Node

    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        if isSync, model.status(for: node) == .online, let sign = model.syncFeed(for: node.id)?.sign {
            content
                // A gap around the sign, so it reads against the symbol. Cut by a path: a blended mask took the whole
                // symbol with it in the sidebar's own rendering.
                .mask { SignGap().fill(style: FillStyle(eoFill: true)) }
                .overlay(alignment: .bottomTrailing) {
                    Group {
                        switch sign {
                        case .moving: Circle().fill(Color.accentText).frame(width: 7, height: 7).padding(2)
                        case .trouble:
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color.accentInk, StatusTone.warn.color)
                                .frame(width: 11, height: 11)
                        }
                    }
                    .offset(x: 2.5, y: 3.5)
                }
                .accessibilityLabel(sign.text)
        } else {
            content
        }
    }
}

private struct SignGap: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        Path { path in
            path.addRect(rect.insetBy(dx: -6, dy: -6))
            path.addEllipse(in: CGRect(x: rect.maxX - 9, y: rect.maxY - 8, width: 12, height: 12))
        }
    }
}

private struct SyncBadge: ViewModifier {
    var isSync: Bool
    var node: Node

    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        if isSync {
            // What was under way when the server went out of reach is nothing to report.
            let isHere = model.status(for: node) == .online, feed = isHere ? model.syncFeed(for: node.id) : nil
            let outside = model.liveQueries(for: node).flatMap { OutsideChangesPanel.query($0) }
            let waiting = isHere && outside?.error == nil ? outside?.value?.events.count ?? 0 : 0
            content
                .badge(feed?.badge.map { Text($0).monospacedDigit() } ?? (waiting > 0 ? Text(waiting.formatted()).monospacedDigit() : nil))
                .help(feed?.sign?.text ?? (waiting > 0 ? "Changed outside Vaulthalla: \(waiting.formatted()) to look at" : ""))
                .task(id: outside.map(ObjectIdentifier.init)) { await outside?.observe(polling: .seconds(60)) }
        } else {
            content
        }
    }
}
