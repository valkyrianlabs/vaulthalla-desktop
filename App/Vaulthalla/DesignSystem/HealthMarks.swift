import AppKit
import Combine
import SwiftUI
import VHNodes

/// The five states of a check, as the web console draws them: each a word and a shape, tinted by its tone.
extension HealthState {
    var tone: StatusTone {
        switch self {
        case .critical: .danger
        case .warning: .warn
        case .healthy: .ok
        case .unknown, .idle: .unknown
        }
    }

    var symbol: String {
        switch self {
        case .critical, .warning, .healthy: tone.symbol
        case .unknown: "questionmark.circle"
        case .idle: "minus.circle"
        }
    }
}

/// A check's state: its symbol and its word, as wide as the widest of them, so a column of chips lines up.
struct HealthStateChip: View {
    var state: HealthState

    var body: some View {
        ZStack {
            ForEach(HealthState.allCases, id: \.self) { chip($0).hidden() }
            chip(state)
                .frame(maxWidth: .infinity)
                .background(state.tone.soft, in: Capsule())
                .overlay { Capsule().strokeBorder(state.tone.line, lineWidth: 1) }
        }
        .fixedSize()
        .animation(Motion.fade(.base), value: state)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.word)
    }

    private func chip(_ state: HealthState) -> some View {
        HStack(spacing: 5) {
            Image(systemName: state.symbol).font(.system(size: 11, weight: .semibold))
            Text(state.word)
        }
        .font(.secondaryText.weight(.medium))
        .foregroundStyle(state.tone.color)
        .padding(.leading, 9)
        .padding(.trailing, 11)
        .frame(height: 24)
    }
}

/// A figure the server reports: when a new reading differs, its digits roll and it is tinted for a moment. A reading that
/// is the same changes nothing, so a poll is never seen.
struct RollingText: View {
    var text: String
    var color: Color = .fg

    @State private var tinted = false

    init(_ text: String, color: Color = .fg) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .monospacedDigit()
            .foregroundStyle(tinted ? Color.accentText : color)
            .contentTransition(Motion.isReduced ? .identity : .numericText())
            .animation(Motion.move(.slow), value: text)
            .task(id: text) {
                // `task` also runs on arrival, which is no change.
                guard shown != nil, shown != text, !Motion.isReduced else { return shown = text }
                shown = text
                withAnimation(Motion.fade(.quick)) { tinted = true }
                // Also when it changes again meanwhile: the next change tints it anew.
                defer { withAnimation(Motion.fade(.long, .exit)) { tinted = false } }
                try? await Task.sleep(for: .seconds(1.2))
            }
    }

    @State private var shown: String?
}

extension View {
    /// Keyboard focus on a row that is a button: a line inside its own edge. The system's ring follows the row's text and
    /// runs over its neighbours.
    func rowFocus(radius: CGFloat = 0) -> some View { modifier(RowFocus(radius: radius)) }
}

extension View {
    /// A row or card that opens on a click opens by keyboard too: where the system's keyboard navigation reaches buttons it
    /// reaches this, and Return or Space opens it. Its own buttons keep their keys.
    func opensByKey(radius: CGFloat = 0, _ action: @escaping () -> Void) -> some View {
        focusable(interactions: .activate)
            .rowFocus(radius: radius)
            .onKeyPress(keys: [.return, .space]) { _ in
                action()
                return .handled
            }
    }
}

private struct RowFocus: ViewModifier {
    var radius: CGFloat
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .focusEffectDisabled()
            .background {
                if isFocused { FocusReveal().accessibilityHidden(true) }
            }
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(Color.accentLine, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// A stand-in for something still on its way, in that thing's own geometry: pass what will stand there.
struct Placeholder: View {
    var width: CGFloat
    var height: CGFloat = 11

    var body: some View {
        RoundedRectangle(cornerRadius: min(height / 2, 6), style: .continuous)
            .fill(Color.surface3)
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }
}

/// In place of ``LiveMarker`` while the server is there and its latest figures are not.
struct LateReading: View {
    var at: Date

    var body: some View {
        Text("Last reading \(at.formatted(date: .omitted, time: .shortened))")
            .help("The latest refresh didn't come through. It is tried again on its own.")
    }
}

/// The page follows the server as it goes. The one thing that keeps moving, and only in front of somebody: it is still in a
/// window that isn't active, under Reduce Motion and while the Mac saves power.
struct LiveMarker: View {
    var help: String

    @Environment(\.appearsActive) private var isInFront
    @State private var isStill = Motion.isStill

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(Color.statusOk)
                .frame(width: 6, height: 6)
                .background {
                    // Taken away rather than stopped: an animation that repeats for ever ends with its view.
                    if isInFront, !isStill, let loop = Motion.loop { LiveRing(loop: loop) }
                }
                .onReceive(Self.changes) { _ in isStill = Motion.isStill }
            Text("Live")
        }
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live. \(help)")
    }

    /// What `Motion.isStill` depends on and no view hears of by itself. The power state is told on any thread.
    private static let changes = NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
        .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
               NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
        .receive(on: DispatchQueue.main)
}

private struct LiveRing: View {
    var loop: Animation

    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(Color.statusOk.opacity(expanded ? 0 : 0.7), lineWidth: 1)
            .scaleEffect(expanded ? 2.4 : 1)
            .animation(loop, value: expanded)
            .onAppear { expanded = true }
    }
}

/// What is there when somebody wants more: its name, what it holds in a line, and its content once opened.
struct NamedDisclosure<Content: View, Accessory: View>: View {
    var title: String
    var summary: String?
    var systemImage: String?
    @Binding var isOpen: Bool
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button(action: toggle) {
                    HStack(spacing: 12) {
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(hovering ? Color.accentText : Color.fgSubtle)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .frame(width: 14)
                        if let systemImage {
                            Image(systemName: systemImage).foregroundStyle(.accentText).frame(width: 20)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).font(.bodyText.weight(.semibold)).foregroundStyle(.fg)
                            if let summary {
                                Text(summary)
                                    .font(.secondaryText)
                                    .foregroundStyle(.fgMuted)
                                    .monospacedDigit()
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .rowFocus(radius: 6)
                .accessibilityValue(isOpen ? "Open" : "Closed")
                accessory
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
            .background(hovering ? Color.surface1 : .clear)
            .contentShape(Rectangle())
            // The accessory's own buttons keep their clicks; the rest of the row opens it.
            .onTapGesture(perform: toggle)
            .onHover { hovering = $0 }

            if isOpen {
                content
                    .padding(.horizontal, 18)
                    .padding(.top, 4)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
        .panelSurface(radius: Theme.radiusCard)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
    }

    private func toggle() { withAnimation(Motion.move(.base)) { isOpen.toggle() } }
}

extension NamedDisclosure where Accessory == EmptyView {
    init(title: String, summary: String? = nil, systemImage: String? = nil, isOpen: Binding<Bool>,
         @ViewBuilder content: () -> Content) {
        self.init(title: title, summary: summary, systemImage: systemImage, isOpen: isOpen, accessory: { EmptyView() },
                  content: content)
    }
}

/// A check mark that draws itself once.
struct DrawnCheck: View {
    @State private var drawn = false

    var body: some View {
        ZStack {
            Circle().trim(from: 0, to: drawn ? 1 : 0).stroke(style: stroke).rotationEffect(.degrees(-90))
            Check().trim(from: 0, to: drawn ? 1 : 0).stroke(style: stroke)
        }
        .foregroundStyle(Color.statusOk)
        .frame(width: 18, height: 18)
        .onAppear { withAnimation(Motion.move(.long)) { drawn = true } }
        .accessibilityHidden(true)
    }

    private var stroke: StrokeStyle { StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round) }

    private struct Check: Shape {
        nonisolated func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.minY + rect.height * 0.52))
                path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.44, y: rect.minY + rect.height * 0.67))
                path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.73, y: rect.minY + rect.height * 0.35))
            }
        }
    }
}
