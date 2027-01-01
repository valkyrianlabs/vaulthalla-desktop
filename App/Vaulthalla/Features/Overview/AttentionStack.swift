import SwiftUI
import VHCore
import VHNodes

/// What needs attention: up to three findings, worst first, each with its sentence and what can be done, the rest behind a
/// count, the silenced ones behind their own. One that clears draws its check, says when, and then yields its space.
struct AttentionStack: View {
    var findings: HealthFindings
    var node: Node
    /// Off while the server doesn't answer: nothing can be done then.
    var isReachable: Bool
    /// To what follows; none while there is nothing to show.
    var gap: CGFloat = 0

    @State private var showsAll = false
    @State private var showsSilenced = false
    /// The list the page showed last, to see what cleared.
    @State private var listed: [HealthFindings.Finding]?
    @State private var cleared: [FindingStack.Cleared] = []

    /// How long a resolved finding stays, so that somebody sees which one it was.
    private static let stay: Duration = .seconds(3.4)

    var body: some View {
        let stack = FindingStack(findings)
        let (entries, folded) = stack.entries(cleared: cleared, all: showsAll)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(entries) { entry in
                Group {
                    if let cleared = entry.cleared {
                        ResolvedCard(cleared: cleared)
                    } else {
                        FindingCard(finding: entry.finding, canManage: findings.canManage && isReachable, node: node.id)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
            HStack(spacing: 18) {
                if folded > 0 || showsAll && stack.attention.count > FindingStack.shown {
                    FoldButton(title: folded > 0 ? "Show \(folded) more" : "Show fewer", isOpen: showsAll) { showsAll.toggle() }
                }
                if stack.silencedCount > 0 {
                    FoldButton(title: "\(stack.silencedCount) silenced", systemImage: "bell.slash", isOpen: showsSilenced) {
                        showsSilenced.toggle()
                    }
                    .help("Silenced findings don't notify you or count on the menu bar. They still count in the server's health.")
                }
            }
            if showsSilenced, stack.silencedCount > 0 {
                SilencedRows(stack: stack, titles: findings.classTitles, canManage: findings.canManage && isReachable, node: node.id)
                    .transition(.opacity)
            }
        }
        .padding(.bottom, entries.isEmpty && stack.silencedCount == 0 ? 0 : gap)
        .onChange(of: findings, initial: true) { _, now in resolve(now) }
        .animation(Motion.move(.base), value: entries.map(\.id))
    }

    /// Only what the server stopped raising: never a poll that says the same, and nothing while it doesn't answer.
    private func resolve(_ now: HealthFindings) {
        guard isReachable else { return }
        defer { listed = FindingStack(now).attention }
        guard let listed else { return }
        let gone = FindingStack.cleared(from: listed, now: now)
        guard !gone.isEmpty else { return }
        withAnimation(Motion.move(.base)) { cleared += gone }
        Task {
            try? await Task.sleep(for: Self.stay)
            withAnimation(Motion.move(.slow, .exit)) { cleared.removeAll { one in gone.contains { $0.id == one.id } } }
        }
    }
}

/// "Show 2 more", "1 silenced".
private struct FoldButton: View {
    var title: String
    var systemImage: String?
    var isOpen: Bool
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button { withAnimation(Motion.move(.base), action) } label: {
            HStack(spacing: 7) {
                Image(systemName: "chevron.forward")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                if let systemImage { Image(systemName: systemImage).imageScale(.small) }
                Text(title).monospacedDigit()
            }
            .font(.secondaryText.weight(.medium))
            .foregroundStyle(hovering ? Color.fg : Color.fgMuted)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(hovering ? Color.surface2 : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityValue(isOpen ? "Open" : "Closed")
    }
}

// MARK: - A finding

private struct FindingCard: View {
    var finding: HealthFindings.Finding
    var canManage: Bool
    var node: NodeID

    @Environment(AppModel.self) private var model
    @State private var hovering = false
    @State private var title = TitleTravel.Anchor()

    private var isInspected: Bool { model.inspectedFinding?.node == node && model.inspectedFinding?.id == finding.id }

    var body: some View {
        let alert = NodeDigest.Alert(finding, canManage: canManage)
        let state = finding.healthState
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 16) {
                words(alert, state).frame(minWidth: 300, idealWidth: 420, maxWidth: .infinity, alignment: .leading)
                FindingButtons(alert: alert, node: node).fixedSize()
            }
            VStack(alignment: .leading, spacing: 12) {
                words(alert, state).frame(maxWidth: .infinity, alignment: .leading)
                FindingButtons(alert: alert, node: node).padding(.leading, 30)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(state.tone.color.opacity(finding.state == .active ? 0.1 : 0.04), in: shape)
        .overlay { shape.strokeBorder(isInspected ? Color.accentLine : state.tone.color.opacity(finding.state == .active ? 0.36 : 0.18), lineWidth: 1) }
        .contentShape(shape)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous) }

    private func words(_ alert: NodeDigest.Alert, _ state: HealthState) -> some View {
        Button { model.inspect(finding.id, on: node, from: title.frame) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: state.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(state.tone.color)
                    .frame(width: 18)
                    .accessibilityLabel(state.word)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(finding.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(.fg)
                            .multilineTextAlignment(.leading)
                            .travelAnchor(title)
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(hovering ? Color.accentText : Color.fgFaint)
                    }
                    Text(finding.message).foregroundStyle(.fgMuted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    FindingSince(finding: finding)
                    FindingStateLine(alert: alert, node: node)
                }
                .font(.bodyText)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rowFocus(radius: 6)
        .help("Why, since when and what can be done")
    }
}

/// "Open since 10:31 AM, 6 h, opened 3 times in 7 days", as time passes; nothing when the server doesn't say.
struct FindingSince: View {
    var finding: HealthFindings.Finding

    var body: some View {
        if let opened = finding.why.openedAt {
            TimelineView(.everyMinute) { context in
                Text([FindingWords.open(since: opened, now: context.date), FindingWords.often(finding.why.openedOften)]
                    .compactMap(\.self).joined(separator: ", "))
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .monospacedDigit()
            }
        }
    }
}

/// The place that remedies it, then Acknowledge, Silence and Turn Back On for an account that may.
struct FindingButtons: View {
    var alert: NodeDigest.Alert
    var node: NodeID

    @Environment(AppModel.self) private var model

    var body: some View {
        let remedies = alert.openableRemedies
        let running = model.findingActivity(for: alert, on: node) == .running
        if !remedies.isEmpty || alert.canManage {
            FlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(remedies) { remedy in
                    Button { model.open(remedy, of: alert, on: node) } label: {
                        HStack(spacing: 6) {
                            Text(remedy.label)
                            Image(systemName: "arrow.forward").imageScale(.small).foregroundStyle(.accentText)
                        }
                    }
                }
                if alert.canManage {
                    if alert.state == .active {
                        Button("Acknowledge", systemImage: "checkmark") { run(.acknowledge) }
                            .help("I have seen this. It stays listed until it clears; you are told again if it gets worse.")
                    }
                    if alert.state != .silenced {
                        Menu("Silence", systemImage: "bell.slash") {
                            ForEach(SilenceDuration.allCases) { duration in
                                Button(duration.title) { run(.silence(duration)) }
                            }
                        }
                        .menuStyle(.button)
                        .fixedSize()
                    }
                    if alert.state != .active {
                        Button("Turn Back On", systemImage: "bell") { run(.turnBackOn) }
                    }
                }
                if running { ProgressView().controlSize(.small) }
            }
            .disabled(running)
        }
    }

    private func run(_ action: HealthFindingAction) {
        Task { await model.act(action, on: alert, node: node) }
    }
}

/// A finding the server raises no more.
private struct ResolvedCard: View {
    var cleared: FindingStack.Cleared

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            DrawnCheck().alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            VStack(alignment: .leading, spacing: 4) {
                Text(cleared.finding.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(.fg)
                Text(cleared.sentence()).foregroundStyle(.fgMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(StatusTone.ok.soft, in: RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous).strokeBorder(StatusTone.ok.line, lineWidth: 1) }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Silenced

private struct SilencedRows: View {
    var stack: FindingStack
    var titles: [String: String]
    var canManage: Bool
    var node: NodeID

    var body: some View {
        let raised = stack.silenced.map { finding -> NodeDigest.Alert in
            var alert = NodeDigest.Alert(finding, canManage: canManage)
            alert.title = finding.name
            return alert
        }
        let alerts = raised + stack.silences.map {
            NodeDigest.Alert(silence: $0, title: titles[$0.findingClass], canManage: canManage)
        }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(alerts.enumerated()), id: \.element.id) { index, alert in
                if index > 0 { Rectangle().fill(Color.line).frame(height: 1) }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(alert.title).fontWeight(.medium).foregroundStyle(.fg)
                        Text(alert.message).font(.secondaryText).foregroundStyle(.fgMuted)
                        FindingStateLine(alert: alert, node: node)
                        if let note = alert.mark?.note, !note.isEmpty {
                            Text("Note: \(note)").font(.secondaryText).foregroundStyle(.fgSubtle)
                        }
                    }
                    Spacer(minLength: 8)
                    FindingActionsMenu(alert: alert, node: node)
                }
                .padding(.vertical, 12)
            }
        }
        .padding(.horizontal, 18)
        .panelSurface(radius: Theme.radiusCard)
    }
}
