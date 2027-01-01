import VHCore
import VHNodes

/// Home in one sentence: how things are, and the few facts behind it. "All is well" is said only when everything that
/// can report did, and reported nothing; what isn't known yet is never called well.
public struct HomeGlance: Sendable, Hashable {
    /// "All is well", "2 things need attention", "Connecting to 3 nodes…".
    public var title: String
    /// The worst of what needs attention; `.ok` only with "All is well".
    public var tone: HomeDashboard.Tone
    /// "All 3 servers online", "38 vaults", "1.16 TB stored", "No open conflicts": only what was reported.
    public var facts: [String]
}

extension HomeDashboard {
    /// How many items stand on the map; the rest are in the list.
    public static let attentionShown = 3

    public var glance: HomeGlance {
        guard welcome == nil else { return HomeGlance(title: "Welcome to Vaulthalla", tone: .neutral, facts: []) }
        if let worst = attention.map(\.tone).min() {
            let n = attention.count
            return HomeGlance(title: n == 1 ? "1 thing needs attention" : "\(n) things need attention", tone: worst, facts: facts)
        }
        if let servers, servers.pairedCount > 0, servers.status.level == .notReporting {
            return HomeGlance(title: servers.status.headline, tone: .neutral, facts: facts)
        }
        let paired = servers?.rows.filter { $0.reachability != .notPaired } ?? []
        let serversAreWell = paired.allSatisfy { if case .reported = $0.health { true } else { false } } && servers?.status.detail == nil
        let macIsWell = thisMac?.vaults.allSatisfy { $0.tone == .ok } ?? true
        return serversAreWell && macIsWell ? HomeGlance(title: "All is well", tone: .ok, facts: facts)
            : HomeGlance(title: "Nothing needs attention", tone: .neutral, facts: facts)
    }

    private var facts: [String] {
        var out: [String] = []
        if let servers {
            if servers.pairedCount > 0 {
                let all = servers.onlineCount == servers.pairedCount
                out.append(servers.pairedCount == 1 ? (all ? "1 server online" : "Server not connected")
                    : all ? "All \(servers.pairedCount) servers online" : "\(servers.onlineCount) of \(servers.pairedCount) servers online")
            }
            if servers.unpairedCount > 0 { out.append("\(servers.unpairedCount) not paired") }
        }
        let held = thisMac?.vaults.count ?? 0
        if let onServers = servers?.vaultCount {
            out.append(Self.count(onServers + held, "vault"))
        } else if thisMac != nil {
            out.append(held == 0 ? "No vaults on this Mac" : "\(Self.count(held, "vault")) on this Mac")
        }
        if let used = servers?.usedBytes { out.append("\(ByteSize.text(used)) stored") }
        if let open = servers?.openConflicts { out.append(open == 0 ? "No open conflicts" : Self.count(Int(open), "open conflict")) }
        return out
    }

    static func count(_ n: Int, _ word: String) -> String { "\(n.formatted()) \(word)\(n == 1 ? "" : "s")" }
}

/// The two ways Home shows the same content.
public enum HomePresentation: String, Sendable, Hashable, CaseIterable {
    case map, list

    /// What Home shows while the person hasn't chosen: the list where the map would be hard to use, which is under
    /// VoiceOver, with less motion and less transparency both asked for, and in a narrow window.
    public static func automatic(width: Double, voiceOver: Bool, reduceMotion: Bool, reduceTransparency: Bool) -> Self {
        voiceOver || (reduceMotion && reduceTransparency) || width < 640 ? .list : .map
    }

    /// What to remember when the person picks one: nothing when it is what Home would show anyway, so a wide window's map
    /// doesn't stick to a narrow one.
    public static func choice(picking picked: Self, automatic: Self) -> Self? { picked == automatic ? nil : picked }
}
