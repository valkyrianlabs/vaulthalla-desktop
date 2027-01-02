import SwiftUI

/// A labelled value. A `nil` value renders "not available": never 0, never a healthy tone.
struct StatTile: View {
    var label: String
    var value: String?
    var systemImage: String?
    var hint: String?
    var tone: StatusTone?
    /// Set when the tile is the subject of a warning the person followed here: an outline in `tone` (or warn).
    var highlighted = false

    @Environment(\.statTilesReserveHint) private var reservesHint
    @Environment(\.tilesFillRow) private var fillsRow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .imageScale(.small)
                        .foregroundStyle(.accentText)
                }
                Text(label.uppercased())
                    .lineLimit(1)
            }
            .eyebrow()
            .foregroundStyle(.fgSubtle)

            if let value {
                HStack(spacing: 6) {
                    // A toned value also says its tone by shape.
                    if let tone { StatusSymbol(tone: tone, size: 13) }
                    Text(value)
                        .font(.groupTitle)
                        .monospacedDigit()
                        .foregroundStyle(tone?.color ?? .fg)
                        .lineLimit(1)
                }
            } else {
                Text("not available")
                    .font(.bodyText)
                    .foregroundStyle(.fgFaint)
                    .frame(minHeight: 24, alignment: .leading)
            }

            if let hint {
                Text(hint)
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .lineLimit(fillsRow ? 2 : 1)
            } else if reservesHint {
                Text(" ").font(.secondaryText).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: fillsRow ? .infinity : nil, alignment: .topLeading)
        .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                .strokeBorder(highlighted ? (tone ?? .warn).line : Color.line, lineWidth: highlighted ? 1.5 : 1)
        }
        .help(hint ?? "")
        .accessibilityElement(children: .combine)
    }
}

/// Lays stat tiles out in as many columns as fit, each row as tall as its tallest tile.
struct StatGrid<Content: View>: View {
    /// The narrowest a tile gets before the grid drops a column.
    var minimum: CGFloat = 170
    var spacing: CGFloat = 10
    /// Every tile keeps a line for its hint, so a row of tiles with and without hints lines up.
    var uniformHeight = false
    @ViewBuilder var content: Content

    var body: some View {
        TileRows(minimum: minimum, spacing: spacing) {
            content
        }
        .environment(\.tilesFillRow, true)
        .environment(\.statTilesReserveHint, uniformHeight)
    }
}

extension EnvironmentValues {
    @Entry var statTilesReserveHint = false
    /// In a ``StatGrid``: a tile without a hint is as tall as its neighbours.
    @Entry var tilesFillRow = false
}

/// Tiles in equal columns. One column fewer than fit where that fills the last row: four tiles stand two by two rather than
/// three and one.
struct TileRows: Layout {
    var minimum: CGFloat
    var spacing: CGFloat = 10

    static func columns(for count: Int, fitting fit: Int) -> Int {
        let most = max(1, min(fit, count))
        guard most > 2, count % most != 0 else { return most }
        let fewer = count % (most - 1)
        return fewer == 0 || (count % most == 1 && fewer > 1) ? most - 1 : most
    }

    private func rows(_ width: CGFloat, _ subviews: Subviews) -> (columns: Int, width: CGFloat, heights: [CGFloat]) {
        let columns = Self.columns(for: subviews.count, fitting: Int((width + spacing) / (minimum + spacing)))
        let tile = max((width - spacing * CGFloat(columns - 1)) / CGFloat(columns), 0)
        return (columns, tile, stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)].map { $0.sizeThatFits(.init(width: tile, height: nil)).height }.max() ?? 0
        })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let asked = proposal.width ?? .infinity
        let width = asked.isFinite ? asked : (minimum + spacing) * CGFloat(subviews.count) - spacing
        let heights = rows(width, subviews).heights
        return CGSize(width: width, height: heights.reduce(0, +) + spacing * CGFloat(heights.count - 1))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let rows = rows(bounds.width, subviews)
        var y = bounds.minY
        for (row, height) in rows.heights.enumerated() {
            for index in row * rows.columns..<min((row + 1) * rows.columns, subviews.count) {
                let x = bounds.minX + CGFloat(index % rows.columns) * (rows.width + spacing)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: .init(width: rows.width, height: height))
            }
            y += height + spacing
        }
    }
}
