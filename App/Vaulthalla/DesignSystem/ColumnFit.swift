import AppKit

/// Keeps as many of a table's columns in view as its width allows. SwiftUI lays a `Table` out at its columns' ideal widths and lets
/// what is left over hang out of the window, though each column says how narrow it may get.
final class ColumnFit {
    private var ideal: [CGFloat] = []
    /// What this set last; empty while the widths are the table's own.
    private var given: [CGFloat] = []
    /// Somebody dragged a column: from then on the widths are theirs.
    private var isTheirs = false

    func fit(_ table: NSTableView) {
        guard !isTheirs, !table.tableColumns.isEmpty, let clip = table.enclosingScrollView?.contentView, clip.bounds.width > 0 else { return }
        let columns = table.tableColumns
        let widths = columns.map(\.width)
        if given.count == widths.count, !Self.same(widths, given), !Self.same(widths, ideal), table.headerView?.resizedColumn ?? -1 >= 0 {
            isTheirs = true
            return
        }
        if given.isEmpty || given.count != widths.count { ideal = widths }
        // The gaps and insets around the columns are the table's.
        let around = table.rect(ofColumn: columns.count - 1).maxX + table.rect(ofColumn: 0).minX - widths.reduce(0, +)
        let over = ideal.reduce(around, +) - clip.bounds.width
        guard over > 0 || !given.isEmpty else { return }
        let gives = zip(ideal, columns).map { max(0, $0 - $1.minWidth) }
        let share = min(1, max(0, over) / max(1, gives.reduce(0, +)))
        let fitted = zip(ideal, gives).map { ($0 - $1 * share).rounded(.down) }
        given = share > 0 ? fitted : []
        guard !Self.same(widths, fitted) else { return }
        for (column, width) in zip(columns, fitted) { column.width = width }
    }

    private static func same(_ a: [CGFloat], _ b: [CGFloat]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1 }
    }
}
