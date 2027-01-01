import AppKit
import SwiftUI

/// A table that shows the columns it has room for (``TableColumnSet``).
struct FittedColumns<Column: TableColumnSet, Content: View>: View {
    var columns = Array(Column.allCases)
    @ViewBuilder var table: (Set<Column>) -> Content

    var body: some View {
        GeometryReader { proxy in table(Column.shown(in: proxy.size.width, of: columns)) }
    }
}

extension TableColumn {
    func sized(_ column: some TableColumnSet) -> Self {
        width(min: column.width.min, ideal: column.width.ideal, max: column.width.max)
    }
}

/// Keeps as many of a table's columns in view as its width allows. SwiftUI lays a `Table` out at its columns' ideal widths and lets
/// what is left over hang out of the window, though each column says how narrow it may get.
@MainActor
final class ColumnFit: NSObject {
    private var ideal: [CGFloat] = []
    /// What this set last; empty while the widths are the table's own.
    private var given: [CGFloat] = []
    /// Somebody dragged a column: from then on the widths are theirs.
    private var isTheirs = false
    private var isFitting = false
    /// Each column's width when it first came, by identifier, and the ones there are now. A column that comes back finds the others
    /// as wide as they became without it.
    private var natural: [String: CGFloat] = [:]
    private var present: [String] = []
    private weak var watched: NSTableView?

    func fit(_ table: NSTableView) {
        if watched !== table {
            watched = table
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSTableView.columnDidResizeNotification, object: table)
        }
        guard !table.tableColumns.isEmpty, let clip = table.enclosingScrollView?.contentView, clip.bounds.width > 0 else { return }
        startOver(table)
        guard !isTheirs else { return }
        // In the middle of a drag, before the table has said so.
        if let header = table.headerView, header.resizedColumn >= 0 { return isTheirs = true }
        let columns = table.tableColumns
        let widths = columns.map(\.width)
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
        isFitting = true
        defer { isFitting = false }
        for (column, width) in zip(columns, fitted) { column.width = width }
        if share == 0 { spread(table) }
        // Narrower columns leave the table as wide as it was: it could be scrolled sideways into nothing.
        table.tile()
    }

    /// After columns came or went: from their own widths, a dragged one from the width it was given.
    private func startOver(_ table: NSTableView) {
        let columns = table.tableColumns, names = columns.map(\.identifier.rawValue)
        guard names != present else { return }
        let isFirst = present.isEmpty
        for (name, column) in zip(names, columns) where natural[name] == nil || (isTheirs && present.contains(name)) { natural[name] = column.width }
        (present, given, isTheirs) = (names, [], false)
        guard !isFirst else { return }
        isFitting = true
        defer { isFitting = false }
        for (name, column) in zip(names, columns) { column.width = natural[name] ?? column.width }
        spread(table)
    }

    /// What is left over goes to all alike, as it did when the table came.
    private func spread(_ table: NSTableView) {
        guard let clip = table.enclosingScrollView?.contentView else { return }
        let columns = table.tableColumns
        var growing = columns
        while !growing.isEmpty {
            let spare = clip.bounds.width - table.rect(ofColumn: columns.count - 1).maxX - table.rect(ofColumn: 0).minX
            guard spare >= CGFloat(growing.count) else { return }
            let each = (spare / CGFloat(growing.count)).rounded(.down)
            for column in growing { column.width = min(column.width + each, column.maxWidth) }
            growing.removeAll { $0.width >= $0.maxWidth }
        }
    }

    /// A column resized by the mouse, though not because the window is.
    @objc private func resized(_ note: Notification) {
        guard !isFitting, let table = watched, table.window?.inLiveResize != true,
              let event = NSApp.currentEvent, [.leftMouseDragged, .leftMouseUp].contains(event.type),
              let header = table.headerView, header.bounds.contains(header.convert(event.locationInWindow, from: nil)) else { return }
        isTheirs = true
    }

    private static func same(_ a: [CGFloat], _ b: [CGFloat]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1 }
    }
}
