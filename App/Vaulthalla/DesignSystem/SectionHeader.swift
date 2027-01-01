import SwiftUI

/// The top of a detail page: an optional cyan eyebrow, the title, a line of context, and trailing actions, which go under
/// it where the page is too narrow for both.
struct SectionHeader<Accessory: View>: View {
    var eyebrow: String?
    var title: String
    var subtitle: String?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        LeadingAndTrailing(minLeading: 240, alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                if let eyebrow {
                    Text(eyebrow.uppercased())
                        .eyebrow()
                        .foregroundStyle(Color.accentText.opacity(0.8))
                }
                Text(title)
                    .font(.pageTitle)
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                        .frame(maxWidth: Theme.proseWidth, alignment: .leading)
                }
            }
            accessory
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SectionHeader where Accessory == EmptyView {
    init(eyebrow: String? = nil, title: String, subtitle: String? = nil) {
        self.init(eyebrow: eyebrow, title: title, subtitle: subtitle, accessory: { EmptyView() })
    }
}

/// Two groups on one line, one at each end; where the first would get less than `minLeading` (its own width, when nil), the
/// second goes under it instead of cutting its own words short.
struct LeadingAndTrailing: Layout {
    var minLeading: CGFloat?
    var alignment = VerticalAlignment.center
    var spacing: CGFloat = 16
    var lineSpacing: CGFloat = 10

    private func arrange(_ width: CGFloat?, _ subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        guard let first = subviews.first else { return (.zero, []) }
        let ends = subviews.dropFirst().map { $0.sizeThatFits(.unspecified) }
        let end = CGSize(width: ends.map(\.width).reduce(0, +) + spacing * CGFloat(max(ends.count - 1, 0)), height: ends.map(\.height).max() ?? 0)
        let total = width ?? first.sizeThatFits(.unspecified).width + (ends.isEmpty ? 0 : spacing + end.width)
        let left = total - (end.width > 0 ? spacing + end.width : 0)
        let isBeside = end.width == 0 || left >= (minLeading ?? first.sizeThatFits(.unspecified).width)
        let start = first.sizeThatFits(.init(width: isBeside ? left : total, height: nil))
        let height = isBeside ? max(start.height, end.height) : start.height + lineSpacing + end.height
        func y(_ h: CGFloat) -> CGFloat { alignment == .bottom ? height - h : alignment == .top ? 0 : (height - h) / 2 }
        var frames = [CGRect(x: 0, y: isBeside ? y(start.height) : 0, width: isBeside ? left : total, height: start.height)]
        var x = isBeside ? total - end.width : 0
        for size in ends {
            frames.append(CGRect(x: x, y: isBeside ? y(size.height) : height - end.height + (end.height - size.height) / 2, width: size.width, height: size.height))
            x += size.width + spacing
        }
        return (CGSize(width: total, height: height), frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(bounds.width, subviews).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }
}
