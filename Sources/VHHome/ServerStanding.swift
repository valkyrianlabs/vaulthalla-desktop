import VHNodes

/// What the list of servers says about one, beside whether it is connected: what it found on itself. Never green for what wasn't
/// answered.
public struct ServerStanding: Sendable, Hashable {
    /// "2 warnings", "No issues"; nil while there is nothing current to say.
    public var words: String?
    public var tone: HomeDashboard.Tone

    public init(_ server: HomeDashboard.Server) {
        let row = HomeDashboard.row(server)
        if server.incompatibility != nil { (words, tone) = ("Needs an update", .warn); return }
        if row.action == .pairAgain { (words, tone) = ("Pair again", .danger); return }
        switch row.health {
        case .reported(let severity, let errors, let warnings):
            if errors > 0 {
                (words, tone) = (errors == 1 ? "1 error" : "\(errors) errors", .danger)
            } else if warnings > 0 {
                (words, tone) = (warnings == 1 ? "1 warning" : "\(warnings) warnings", .warn)
            } else if ["unknown", "unavailable"].contains(severity.lowercased()) {
                (words, tone) = (nil, .neutral)
            } else {
                // What is left was acknowledged or silenced.
                (words, tone) = ("No issues", .ok)
            }
        case .notConnected, .checking, .notShared, .notReported, .failed:
            (words, tone) = (nil, .neutral)
        }
    }

    /// Whether the list marks the server: somebody is asked for.
    public var asksForSomeone: Bool { tone == .warn || tone == .danger }
}
