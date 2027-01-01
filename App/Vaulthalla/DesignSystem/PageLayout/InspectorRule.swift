/// When the details of a table's selected row show. Beside the table they follow the selection. Where they would cover the table,
/// walking it with the keys only moves the selection: a click opens them, and so do Return and Space on the row.
nonisolated struct InspectorRule: Equatable {
    /// Why they are out of sight for now, though the person didn't put them away for good.
    private enum Away { case closed, walked }

    private var away: Away?

    /// Another row is selected, or none. Answers whether the details are shown from here on.
    /// - Parameters:
    ///   - isShown: whether they were.
    ///   - hadSubject: whether anything was selected before.
    ///   - byKeys: the keys moved the selection.
    ///   - covers: they would stand over the table.
    mutating func selected(isShown: Bool, hadSubject: Bool, hasSubject: Bool, byKeys: Bool, covers: Bool) -> Bool {
        guard hasSubject else { return isShown }
        // Open already, they follow.
        if covers, byKeys, !(isShown && hadSubject) {
            if isShown { away = .walked }
            return false
        }
        if away != nil {
            away = nil
            return true
        }
        return isShown
    }

    /// Closed for the row they were about.
    mutating func close() { away = .closed }

    /// Shown or hidden by the person's own doing.
    mutating func shown() { away = nil }

    /// The window has room for both again: what only the keys held back shows.
    mutating func madeRoom(isShown: Bool) -> Bool {
        guard away == .walked else { return isShown }
        away = nil
        return true
    }

    /// Return or Space on the selected row. False: the key is the table's own.
    static func opensByKey(isShown: Bool, hasSubject: Bool, covers: Bool) -> Bool { covers && hasSubject && !isShown }
}
