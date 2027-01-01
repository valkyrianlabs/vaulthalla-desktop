import Foundation

/// What the realm draws: this Mac, the servers it is paired with, their vaults and the buckets behind them, and what
/// moves between them. Plain values with no dependency on the app, which adapts its own models into one of these.
///
/// The renderer never makes anything up. A link without a figure above zero carries no particles, and only what is
/// named here is drawn.
public struct FlowScene: Sendable, Hashable {
    public var nodes: [FlowNode]
    public var links: [FlowLink]

    public init(nodes: [FlowNode] = [], links: [FlowLink] = []) {
        self.nodes = nodes
        self.links = links
    }

    /// Everything moving now, in bytes per second.
    public var bytesPerSecond: Double { links.reduce(0) { $0 + $1.bytesPerSecond } }
    public var isMoving: Bool { links.contains { $0.bytesPerSecond > 0 } }
}

public struct FlowNode: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable, CaseIterable { case thisMac, server, vault, bucket }

    /// Each state has its own shape as well as its own colour (`FlowPalette`): a closed ring, a ring with a triangle, a
    /// broken ring with a cross, a dotted ring with no light.
    public enum State: Int, Sendable, Hashable, CaseIterable {
        case healthy, idle, warning, error, offline
        /// Not known (still connecting, not reporting): never drawn as healthy.
        case unknown

        public var isTrouble: Bool { self == .warning || self == .error || self == .offline }
    }

    public var id: String
    public var name: String
    /// The line under the name ("1.10 TB", "Offline since 14:02"). The app words it.
    public var detail: String?
    public var kind: Kind
    public var state: State
    /// The node this one lives on: a vault's server, or this Mac. Buckets need none; they stand behind their vaults.
    public var home: String?
    /// How many vaults this one stands for: 1, or as many as were folded into it.
    public var count: Int

    public init(id: String, name: String, detail: String? = nil, kind: Kind, state: State = .healthy, home: String? = nil, count: Int = 1) {
        self.id = id
        self.name = name
        self.detail = detail
        self.kind = kind
        self.state = state
        self.home = home
        self.count = count
    }
}

public struct FlowLink: Sendable, Hashable, Identifiable {
    public enum State: Int, Sendable, Hashable, CaseIterable {
        case connected
        /// Work is waiting and nothing moves: the strand is cut in the middle and what waits queues before the cut.
        case stalled
        /// The last attempts failed: the strand is in pieces.
        case failing
        /// One end is unreachable: a dotted, colourless strand.
        case down
    }

    /// Each activity has its own particle shape and direction, so they differ without colour.
    public enum Activity: Int, Sendable, Hashable, CaseIterable {
        /// `from` to `to`, long comets.
        case uploading
        /// `to` to `from`, long comets.
        case downloading
        /// Beads, both ways.
        case syncing
        /// `from` to `to`, two strands wound around the link.
        case mirroring
    }

    public struct Flow: Sendable, Hashable {
        public var activity: Activity
        public var bytesPerSecond: Double

        public init(_ activity: Activity, bytesPerSecond: Double) {
            self.activity = activity
            self.bytesPerSecond = bytesPerSecond
        }
    }

    public var id: String
    public var from: String
    public var to: String
    public var state: State
    public var flows: [Flow]
    /// Files or parts that wait on a stalled link, when known.
    public var waiting: Int
    /// A few words shown on the link when it needs attention ("Stalled 4 min").
    public var note: String?
    /// What it carried lately (the host says over how long), in bytes: a used link is a little clearer than an unused one,
    /// and stands as still.
    public var carried: Double

    public init(id: String? = nil, from: String, to: String, state: State = .connected, flows: [Flow] = [], waiting: Int = 0,
                note: String? = nil, carried: Double = 0) {
        self.id = id ?? "\(from)→\(to)"
        self.from = from
        self.to = to
        self.state = state
        self.flows = flows
        self.waiting = waiting
        self.note = note
        self.carried = carried
    }

    /// What really moves. Only a connected link moves anything, whatever stale figures it still carries.
    public var bytesPerSecond: Double {
        state == .connected ? flows.reduce(0) { $0 + FlowRate.clean($1.bytesPerSecond) } : 0
    }
}

extension FlowScene {
    /// The scene with each home's quiet vaults folded into one ("14 more vaults"), so a server with dozens still reads
    /// at a glance. What moves or needs attention stays on its own, and so does `keep`, before the rest in scene order.
    /// Buckets that end up behind the folded vaults only are left out.
    public func condensed(vaultsPerHome limit: Int = 6, keep: Set<FlowNode.ID> = []) -> FlowScene {
        var busy = keep
        for link in links where link.bytesPerSecond > 0 || link.state == .stalled || link.state == .failing {
            busy.formUnion([link.from, link.to])
        }
        var folded: [String: String] = [:]  // vault -> the node standing in for it
        var stands: [String: FlowNode] = [:]
        let homes = Dictionary(grouping: nodes.filter { $0.kind == .vault && $0.home != nil }, by: { $0.home! })
        for (home, vaults) in homes where vaults.count > max(limit, 1) {
            let telling = vaults.filter { busy.contains($0.id) || $0.state == .warning || $0.state == .error }
            let room = max(limit - 1 - telling.count, 0)
            let quiet = vaults.filter { !telling.contains($0) }.dropFirst(room)
            guard quiet.count > 1 else { continue }
            let id = "\(home)#more"
            for vault in quiet { folded[vault.id] = id }
            let state: FlowNode.State = quiet.allSatisfy { $0.state == .offline } ? .offline
                : quiet.contains { $0.state == .unknown } ? .unknown : .idle
            stands[id] = FlowNode(id: id, name: "\(quiet.count) more vaults", kind: .vault, state: state, home: home, count: quiet.count)
        }
        guard !folded.isEmpty else { return self }

        var out = FlowScene()
        var placed: Set<String> = []
        let keptLinks = links.filter { folded[$0.from] == nil && folded[$0.to] == nil }
        let wasLinked = Set(links.flatMap { [$0.from, $0.to] }), stillLinked = Set(keptLinks.flatMap { [$0.from, $0.to] })
        for node in nodes {
            if let id = folded[node.id] {
                if placed.insert(id).inserted, let stand = stands[id] { out.nodes.append(stand) }
            } else if node.kind != .bucket || !wasLinked.contains(node.id) || stillLinked.contains(node.id) {
                out.nodes.append(node)
            }
        }
        out.links = keptLinks
        return out
    }

    /// The scene for a narrow view: every quiet vault folds into its server (or this Mac), which then says how many it
    /// holds ("+17 vaults"). What moves or needs attention stays, and so do the vaults of `open` and the nodes in `keep`.
    func foldingQuietVaults(open: FlowNode.ID? = nil, keep: Set<FlowNode.ID> = []) -> FlowScene {
        var busy = keep
        for link in links where link.bytesPerSecond > 0 || link.state == .stalled || link.state == .failing {
            busy.formUnion([link.from, link.to])
        }
        let homes = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var folded: [FlowNode.ID: Int] = [:], gone: Set<FlowNode.ID> = []
        for vault in nodes where vault.kind == .vault && !busy.contains(vault.id) {
            guard let id = vault.home, id != open, let home = homes[id], vault.state != .warning, vault.state != .error,
                  vault.state != .offline || home.state == .offline else { continue }
            folded[id, default: 0] += max(vault.count, 1)
            gone.insert(vault.id)
        }
        guard !gone.isEmpty else { return self }
        var out = self
        out.links.removeAll { gone.contains($0.from) || gone.contains($0.to) }
        let wasLinked = Set(links.flatMap { [$0.from, $0.to] }), stillLinked = Set(out.links.flatMap { [$0.from, $0.to] }).union(keep)
        out.nodes.removeAll { gone.contains($0.id) || ($0.kind == .bucket && wasLinked.contains($0.id) && !stillLinked.contains($0.id)) }
        for i in out.nodes.indices {
            guard let count = folded[out.nodes[i].id], !out.nodes[i].state.isTrouble else { continue }
            out.nodes[i].detail = "+\(count) vault\(count == 1 ? "" : "s")"
        }
        return out
    }

    // MARK: What belongs together

    /// A node and what lives on it: the links that touch one of these are its links.
    func core(of id: FlowNode.ID) -> Set<FlowNode.ID> { Set(nodes.filter { $0.id == id || $0.home == id }.map(\.id)) }

    /// What stays lit when `id` is selected: the node, its home, its vaults, and what any of them is linked to.
    func related(to id: FlowNode.ID) -> Set<FlowNode.ID> {
        let core = core(of: id)
        var out = core
        if let home = nodes.first(where: { $0.id == id })?.home { out.insert(home) }
        for link in links where core.contains(link.from) || core.contains(link.to) { out.formUnion([link.from, link.to]) }
        return out
    }

    /// The order Tab and VoiceOver walk: this Mac and its vaults, each server followed by its vaults, then the buckets.
    var readingOrder: [FlowNode.ID] {
        let hosts = nodes.filter { $0.kind == .thisMac } + nodes.filter { $0.kind == .server }
        var out = hosts.flatMap { host in [host.id] + nodes.filter { $0.kind == .vault && $0.home == host.id }.map(\.id) }
        let seen = Set(out)
        out += nodes.filter { !seen.contains($0.id) && $0.kind == .vault }.map(\.id) + nodes.filter { $0.kind == .bucket }.map(\.id)
        return out
    }

    /// One node in words, for VoiceOver: name, kind, state, the line under it, where it lives, and each of its links that
    /// moves or needs attention.
    public func summary(of id: FlowNode.ID) -> String? {
        guard let node = nodes.first(where: { $0.id == id }) else { return nil }
        let names = Dictionary(nodes.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        var words = [node.name]
        // "This Mac, this Mac" says nothing twice.
        if node.name.lowercased() != node.kind.words.lowercased() { words.append(node.kind.words) }
        words.append(node.state.words)
        if let detail = node.detail, !detail.isEmpty { words.append(detail) }
        if node.kind == .vault, let home = node.home.flatMap({ names[$0] }) { words.append("on \(home)") }
        var sentences = [words.joined(separator: ", ")]
        for link in links where link.from == id || link.to == id {
            guard let from = names[link.from], let to = names[link.to] else { continue }
            var parts: [String] = []
            if link.state != .connected {
                parts.append(link.note ?? link.state.words)
                if link.waiting > 0 { parts.append("\(link.waiting) waiting") }
            } else {
                parts = link.flows.filter { FlowRate.clean($0.bytesPerSecond) > 0 }.map { "\($0.activity.words) \(FlowRate.text($0.bytesPerSecond))" }
            }
            if !parts.isEmpty { sentences.append("\(from) to \(to): \(parts.joined(separator: ", "))") }
        }
        return sentences.joined(separator: ". ")
    }
}

extension FlowNode.Kind {
    var words: String {
        switch self {
        case .thisMac: "this Mac"
        case .server: "server"
        case .vault: "vault"
        case .bucket: "bucket"
        }
    }
}

extension FlowNode.State {
    var words: String {
        switch self {
        case .healthy: "healthy"
        case .idle: "idle"
        case .warning: "warning"
        case .error: "error"
        case .offline: "offline"
        case .unknown: "status unknown"
        }
    }
}

extension FlowLink.State {
    var words: String {
        switch self {
        case .connected: "connected"
        case .stalled: "stalled"
        case .failing: "failing"
        case .down: "not connected"
        }
    }
}

extension FlowLink.Activity {
    var words: String {
        switch self {
        case .uploading: "uploading"
        case .downloading: "downloading"
        case .syncing: "syncing"
        case .mirroring: "mirroring"
        }
    }
}
