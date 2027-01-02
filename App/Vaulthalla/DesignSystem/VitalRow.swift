import SwiftUI
import VHNodes

/// One thing that is looked after, in a row: its name, the fact most worth knowing, its figure with the last day of it, and its
/// state. Of a server (Health's checks) or of a vault. Loading, the row is there with nothing in it yet.
struct VitalRow: View {
    var symbol: String
    var title: String
    /// nil while loading.
    var state: HealthState?
    var fact: String
    var figure: String?
    var trend: HealthTrend?
    var window: ClosedRange<Date>?
    /// Off while these are only the last readings.
    var isFresh: Bool
    /// Of the list it is in.
    var width: CGFloat
    /// What the names of a list share, side by side with the facts.
    var nameWidth: CGFloat = 104
    /// Its detail is open beside the list.
    var isOpen = false
    var leads = true
    var help: String
    var action: () -> Void

    @State private var hovering = false

    /// From here on there is room for the last day; and from there, for the name and the fact side by side.
    static let sparkWidth: CGFloat = 560
    private static let wide: CGFloat = 800
    /// Under this, beside an open detail in a small window, the state's word would leave none to the fact.
    private static let compact: CGFloat = 400

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(.plain)
            .rowFocus()
            .disabled(!leads)
            .onHover { hovering = $0 && leads }
            .help(leads ? help : "")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(state.map { [$0.word, fact, figure].compactMap(\.self).joined(separator: ", ") } ?? "Loading")
            .accessibilityAddTraits(isOpen ? [.isButton, .isSelected] : .isButton)
    }

    private var label: some View {
        HStack(spacing: width < Self.compact ? 12 : 16) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(.accentText)
                .frame(width: 34, height: 34)
                .background(.surface2, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(Color.line, lineWidth: 1) }
            if width >= Self.wide {
                name.frame(width: nameWidth, alignment: .leading)
                factText.frame(maxWidth: .infinity, alignment: .leading)
                figureText
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    if width < Self.sparkWidth {
                        name
                    } else {
                        // A figure that has no room beside the name gives way to it: the detail has it too.
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                name.fixedSize()
                                Spacer(minLength: 0)
                                figureText
                            }
                            name
                        }
                    }
                    factText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if width >= Self.sparkWidth {
                ZStack {
                    if state == nil {
                        Placeholder(width: 120, height: 2)
                    } else if let trend, let window {
                        Sparkline(trend: trend, window: window).opacity(isFresh ? 1 : 0.4)
                    }
                }
                .frame(width: 120, height: 26)
            }
            if let state, width < Self.compact {
                Image(systemName: state.symbol).font(.system(size: 15, weight: .medium)).foregroundStyle(state.tone.color)
            } else if let state {
                HealthStateChip(state: state)
            } else {
                HealthStateChip(state: .healthy).hidden().overlay { Capsule().fill(Color.surface3) }
            }
            Image(systemName: "chevron.forward")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovering || isOpen ? Color.accentText : Color.fgFaint)
                .opacity(leads ? 1 : 0)
        }
        .font(.bodyText)
        .padding(.horizontal, 20)
        .frame(minHeight: 60)
        .padding(.vertical, 3)
        .background(isOpen ? Color.selection : hovering ? Color.surface1 : .clear)
        .contentShape(Rectangle())
    }

    private var name: some View {
        Text(title).font(.bodyText.weight(.semibold)).foregroundStyle(.fg).lineLimit(1)
    }

    @ViewBuilder private var factText: some View {
        if state != nil {
            RollingText(fact, color: isFresh ? .fgMuted : .fgFaint)
                .multilineTextAlignment(.leading)
                // In a narrow list the words get the lines they need: they say why.
                .lineLimit(width < Self.wide ? 5 : 2)
        } else {
            Placeholder(width: 190).frame(height: 17)
        }
    }

    @ViewBuilder private var figureText: some View {
        if state != nil {
            if let figure {
                RollingText(figure, color: isFresh ? .fgMuted : .fgFaint).font(.secondaryText).lineLimit(1).fixedSize()
            }
        } else {
            Placeholder(width: 84)
        }
    }
}
