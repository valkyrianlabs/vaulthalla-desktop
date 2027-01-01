public import VHFlow
import VHNodes

/// What changed between two looks at Home's map, as the events it shows once (``FlowEvent``).
///
/// The first look only learns how things stand: opening Home doesn't replay what was already so. A server that is still
/// connecting says nothing yet, and one that comes back is asked anew: what its rounds and findings did meanwhile isn't
/// news from now. Each place says one thing at a time, the most urgent.
public struct HomePulse: Sendable {
    private var servers: [FlowNode.ID: HomeRealm.ServerFacts] = [:]
    private var links: [FlowLink.ID: HomeRealm.LinkFacts] = [:]

    public init() {}

    public mutating func take(_ realm: HomeRealm) -> [FlowEvent] {
        var events: [FlowEvent] = []
        for (id, now) in realm.serverFacts.sorted(by: { $0.key < $1.key }) {
            let before = servers[id]
            var kept = now
            // Connecting isn't an answer: how it stood before counts until there is one.
            if now.reach == nil { kept = before ?? now }
            servers[id] = kept
            guard let before, now.reach != nil else { continue }
            if before.reach != .online, now.reach == .online {
                if before.reach != nil { events.append(FlowEvent(.found, at: .node(id))) }
            } else if before.reach == .online, now.reach != .online {
                events.append(FlowEvent(now.reach == .refused ? .alarmed : .lost, at: .node(id)))
            } else if let old = before.findings, let new = now.findings {
                if let kind = Self.findings(old, new) { events.append(FlowEvent(kind, at: .node(id))) }
            } else if now.findings == nil {
                // Not known for a moment: compared with the last that was.
                servers[id]?.findings = before.findings
            }
        }
        servers = servers.filter { realm.serverFacts[$0.key] != nil }

        for (id, now) in realm.linkFacts.sorted(by: { $0.key < $1.key }) {
            guard now.state != .down else { links[id] = nil; continue }
            let before = links.updateValue(now, forKey: id)
            guard let before, let kind = Self.change(before, now) else { continue }
            let homes = [now.vault, now.home].compactMap(\.self)
            events.append(kind == .cleared ? FlowEvent(kind, at: .node(now.vault ?? id), homes: homes)
                : FlowEvent(kind, at: .link(id), isInward: (kind == .started ? now : before).isInward, homes: homes))
        }
        links = links.filter { realm.linkFacts[$0.key] != nil }
        return events
    }

    /// Each finding with its rank, 0 for an error: something new or worse first, else something gone.
    private static func findings(_ old: [String: Int], _ new: [String: Int]) -> FlowEvent.Kind? {
        let worse = new.filter { id, rank in rank < old[id] ?? 2 }.values.min()
        if let worse { return worse == 0 ? .alarmed : .warned }
        return old.contains { id, rank in rank < 2 && new[id] == nil } ? .cleared : nil
    }

    private static func change(_ old: HomeRealm.LinkFacts, _ new: HomeRealm.LinkFacts) -> FlowEvent.Kind? {
        if new.state == .stalled, old.state != .stalled { return .stalled }
        if let last = new.last, last.run != old.last?.run {
            switch last.outcome {
            case .failed: return .failed
            // A round that found nothing to do is no event: most are.
            case .done where last.hadWork: return .finished
            case .done, .stopped: break
            }
        } else if new.last == nil {
            // No rounds to go by (a mirror, a vault of this Mac's).
            if new.state == .failing, old.state != .failing { return .failed }
            if old.state == .failing || old.state == .stalled, new.state == .connected, new.running == nil { return .cleared }
        }
        if let run = new.running, run.hasWork, !(old.running?.id == run.id && old.running?.hasWork == true) { return .started }
        return nil
    }
}
