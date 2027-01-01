import SwiftUI

/// The content container: a solid raised fill with a faint rim light and a hairline border (the web's `.panel`).
struct Panel<Content: View, Actions: View>: View {
    enum Size {
        /// 14 pt corners: tiles, compact cards.
        case card
        /// 20 pt corners: page-level groups.
        case panel

        var radius: CGFloat { self == .card ? Theme.radiusCard : Theme.radiusPanel }
    }

    var title: String?
    var subtitle: String?
    var size: Size = .panel
    var padded = true
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions

    @Environment(\.isNestedPanel) private var isNested

    var body: some View {
        if isNested {
            // Inside a disclosure that already names it: no second surface and no second title.
            VStack(alignment: .leading, spacing: 14) {
                if subtitle != nil || Actions.self != EmptyView.self {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if let subtitle {
                            Text(subtitle).font(.secondaryText).foregroundStyle(.fgSubtle)
                                .frame(maxWidth: Theme.proseWidth, alignment: .leading)
                        }
                        Spacer(minLength: 0)
                        actions
                    }
                }
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            surface
        }
    }

    private var surface: some View {
        VStack(alignment: .leading, spacing: 12) {
            if title != nil || Actions.self != EmptyView.self {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let title {
                            Text(title)
                                .font(.groupTitle)
                                .foregroundStyle(.fg)
                        }
                        if let subtitle {
                            // Prose keeps a readable line length however wide the panel gets.
                            Text(subtitle)
                                .font(.secondaryText)
                                .foregroundStyle(.fgSubtle)
                                .frame(maxWidth: Theme.proseWidth, alignment: .leading)
                        }
                    }
                    Spacer(minLength: 0)
                    actions
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
            }
            content
                .padding(.horizontal, padded ? 20 : 0)
                .padding(.bottom, padded ? 20 : 0)
                .padding(.top, padded && title == nil ? 20 : 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(radius: size.radius)
    }
}

extension EnvironmentValues {
    /// Whether a panel stands in a named disclosure, which already is its surface and its title.
    @Entry var isNestedPanel = false
}

extension Panel where Actions == EmptyView {
    init(
        title: String? = nil,
        subtitle: String? = nil,
        size: Size = .panel,
        padded: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: title, subtitle: subtitle, size: size, padded: padded, content: content, actions: { EmptyView() })
    }
}

extension View {
    /// The panel fill, rim light and hairline, for custom containers that need the same surface.
    func panelSurface(radius: CGFloat = Theme.radiusPanel) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            shape.fill(Color.canvasRaised)
        }
        .overlay {
            shape.strokeBorder(Color.line, lineWidth: 1)
        }
        .overlay(alignment: .top) {
            // Rim light: the web's `inset 0 1px 0 rgb(255 255 255 / 0.04)`.
            shape.inset(by: 1)
                .stroke(Color.white.opacity(0.04), lineWidth: 1)
                .mask(alignment: .top) { Rectangle().frame(height: 2) }
        }
    }
}

/// A two-column key/value list for detail views (the web's `DefinitionList`). `accessory` adds a view after a
/// term's value (an owner's home server pill).
struct DefinitionList<Accessory: View>: View {
    var items: [(term: String, value: String)]
    var monospacedValues: Set<String> = []
    /// A fixed term column, so stacked lists (an inspector's sections) line up.
    var termWidth: CGFloat?
    @ViewBuilder var accessory: (String) -> Accessory

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 10) {
            ForEach(items, id: \.term) { item in
                GridRow {
                    Text(item.term)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .gridColumnAlignment(.leading)
                        .frame(width: termWidth, alignment: .leading)
                    // The accessory goes under a value it leaves no room for, never squeezes it.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            value(item)
                            accessory(item.term)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            value(item)
                            accessory(item.term)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.bodyText)
    }

    private func value(_ item: (term: String, value: String)) -> some View {
        Text(item.value)
            .foregroundStyle(.fg)
            .fontDesign(monospacedValues.contains(item.term) ? .monospaced : .default)
            .textSelection(.enabled)
    }
}

extension DefinitionList where Accessory == EmptyView {
    init(items: [(term: String, value: String)], monospacedValues: Set<String> = [], termWidth: CGFloat? = nil) {
        self.init(items: items, monospacedValues: monospacedValues, termWidth: termWidth, accessory: { _ in EmptyView() })
    }
}
