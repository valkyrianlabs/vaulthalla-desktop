/// How often a server has come back while somebody looked at one of its pages: each time the page's picture says so once.
///
/// The first look only learns how things stand. A server that is still connecting, or whose first answers are on their way, says
/// nothing yet: what was known before counts until it does.
public struct ServerReturns: Sendable, Equatable {
    public private(set) var count = 0
    private var isGone = false

    public init() {}

    /// `isHere`: it answers, or it doesn't; nil while that isn't known.
    public mutating func look(isHere: Bool?) {
        guard let isHere else { return }
        if isHere, isGone { count += 1 }
        isGone = !isHere
    }
}
