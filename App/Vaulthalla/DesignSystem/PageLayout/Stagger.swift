/// How marks that arrive together follow one another: the more there are, the closer, so that the last is never long in coming.
nonisolated enum Stagger {
    static let closest = 0.009, widest = 0.070
    /// What all of them take, as far as the closest step allows.
    static let whole = 0.62

    /// Seconds before the mark at `position` of `count` comes.
    static func delay(at position: Int, of count: Int) -> Double {
        guard count > 1 else { return 0 }
        return Double(min(max(position, 0), count - 1)) * min(max(whole / Double(count - 1), closest), widest)
    }
}
