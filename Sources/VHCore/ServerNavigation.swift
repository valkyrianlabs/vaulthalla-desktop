public import Foundation
public import Observation

/// Where the window is among the servers, and what somebody is only looking at.
///
/// - The **current** server is the one the app works on: its page shows, the Node menu, Refresh, the cost bell, reports and the
///   palette's "here" mean it. Only a choice makes a server current (``enter(_:section:)``): its name, one of its pages, a menu
///   item, a link, a notification. It stays current while Home or another page of no server shows.
/// - The **entered** server is the current one while one of its pages shows. The sidebar is then that server's: the others are
///   folded away, and its own row is the switcher.
/// - The **browsed** server is one whose pages are unfolded in the list of servers, to look at what it has. Nothing outside that
///   list reads it: no page, no request, no menu follows it, and it is never saved with the window.
@Observable
public final class ServerNavigation {
    public private(set) var current: NodeID?
    /// The current server's page, shown while it is entered.
    public private(set) var section: NodeSection = .overview
    /// Home, All Nodes or another page that belongs to no one server shows.
    public private(set) var isAway = true
    public private(set) var browsed: NodeID?
    /// How the entered server was come to: what moves in, and from where.
    public private(set) var arrival: Arrival?
    /// The page each server was last on during this run.
    @ObservationIgnored private var memory = NodeSectionMemory()

    public struct Arrival: Equatable, Sendable {
        public var server: NodeID
        /// From another server, by the switcher or a link, rather than from the list.
        public var isSwitch: Bool
        /// Whether what arrives comes from below (1), as what stands further down the list does, or from above (-1).
        public var side: Int
        public var at: Date

        /// Whether it is happening now, rather than something a row or page that appears later has to do with.
        public func isUnderWay(now: Date = .now) -> Bool { (0..<0.5).contains(now.timeIntervalSince(at)) }
    }

    public init() {}

    public var entered: NodeID? { isAway ? nil : current }

    /// The part a window restores.
    public var selection: RestorableSelection {
        RestorableSelection(allNodes: isAway, node: current?.rawValue, section: section)
    }

    // MARK: Choosing

    /// Makes a server the current one and shows `section`, or the page this run last showed for it, or its Overview. `order`: the
    /// servers as listed.
    public func enter(_ server: NodeID, section: NodeSection? = nil, order: [NodeID] = [], now: Date = .now) {
        let section = memory.landing(on: server.rawValue, section: section)
        if entered != server {
            let from = entered.flatMap(order.firstIndex(of:)), to = order.firstIndex(of: server)
            let isAbove = if let from, let to { to < from } else { false }
            arrival = Arrival(server: server, isSwitch: entered != nil, side: isAbove ? -1 : 1, at: now)
        }
        if current != server { current = server }
        if self.section != section { self.section = section }
        if isAway { isAway = false }
        memory.record(selection)
    }

    /// Shows a page of no server. The current one stays current, and the list is unfolded as it was left.
    public func leave() {
        if !isAway { isAway = true }
    }

    /// A window's saved selection. False: it names no server this Mac has, or showed none; a page of no
    /// server shows then.
    @discardableResult
    public func restore(_ saved: RestorableSelection, among servers: [NodeID]) -> Bool {
        guard let node = saved.node.map(NodeID.init(rawValue:)), servers.contains(node) else {
            (current, section, isAway) = (nil, .overview, true)
            return false
        }
        if saved.allNodes {
            (current, section, isAway) = (node, memory.landing(on: node.rawValue), true)
            return false
        }
        enter(node, section: saved.section, order: servers)
        // Nobody went anywhere: the window is where it was.
        arrival = nil
        return true
    }

    /// The servers this Mac still has. True: the current one went, and nothing takes its place until somebody chooses.
    public func keep(only servers: [NodeID]) -> Bool {
        memory.keep(only: Set(servers.map(\.rawValue)))
        if let browsed, !servers.contains(browsed) { self.browsed = nil }
        guard let current, !servers.contains(current) else { return false }
        (self.current, section, isAway) = (nil, .overview, true)
        return true
    }

    // MARK: Looking

    /// Unfolds a server's pages in the list, folding the ones unfolded before, or folds them.
    public func browse(_ server: NodeID, _ unfolded: Bool = true) {
        if unfolded {
            if browsed != server { browsed = server }
        } else if browsed == server {
            browsed = nil
        }
    }

    /// The sidebar's rows about servers: every server, the browsed one with its pages; or the entered one and all it has.
    public func rows(_ servers: [NodeID], sections: (NodeID) -> [NodeSection]) -> [ServerRow] {
        if let entered, servers.contains(entered) {
            return [.server(entered)] + sections(entered).map { .page(entered, $0) }
        }
        return ServerRow.list(servers, browsed: browsed, sections: sections)
    }

    // MARK: Keys

    public enum Key: Sendable { case left, right, go }

    public enum Step: Equatable, Sendable {
        case browse(NodeID, Bool)
        /// The keyboard goes to this row; nothing opens.
        case stand(ServerRow)
        case enter(NodeID, NodeSection?)
        case openSwitcher
    }

    /// What a key does on a row of the sidebar (`go`: Return or Space). nil: nothing, and the key is somebody else's.
    public func step(_ key: Key, at row: ServerRow) -> Step? {
        switch row {
        case .server(let server) where server == entered:
            key == .left ? nil : .openSwitcher
        case .page(let server, _) where server == entered:
            key == .left ? .stand(.server(server)) : nil
        default: row.step(key, browsed: browsed)
        }
    }

    /// Whether walking onto a row with the arrow keys opens it, as it does for the pages of the entered server. In the list of
    /// servers it only stands there, until Return.
    public func opensOnArrival(_ row: ServerRow) -> Bool {
        if case .page(let server, _) = row { server == entered } else { false }
    }
}

/// A row about a server, in the sidebar and in the switcher.
public enum ServerRow: Hashable, Sendable {
    case server(NodeID)
    case page(NodeID, NodeSection)
    /// The rest of what a browsed server has: it opens the server.
    case more(NodeID)

    public var server: NodeID {
        switch self {
        case .server(let id), .page(let id, _), .more(let id): id
        }
    }

    public var isServer: Bool { if case .server = self { true } else { false } }

    /// What unfolds under a server to look at.
    public static let preview: [NodeSection] = [.overview, .files, .vaults]

    static func list(_ servers: [NodeID], browsed: NodeID?, sections: (NodeID) -> [NodeSection]) -> [ServerRow] {
        servers.flatMap { server -> [ServerRow] in
            guard server == browsed else { return [.server(server)] }
            let all = sections(server), first = preview.filter(all.contains)
            return [.server(server)] + first.map { .page(server, $0) } + (all.count > first.count ? [.more(server)] : [])
        }
    }

    /// In a list of servers.
    func step(_ key: ServerNavigation.Key, browsed: NodeID?) -> ServerNavigation.Step? {
        switch (self, key) {
        case (.server(let id), .left): browsed == id ? .browse(id, false) : nil
        case (.server(let id), .right): browsed == id ? nil : .browse(id, true)
        case (.server(let id), .go), (.more(let id), .go): .enter(id, nil)
        case (.page(let id, let section), .go): .enter(id, section)
        case (.page(let id, _), .left), (.more(let id), .left): .stand(.server(id))
        case (.page, .right), (.more, .right): nil
        }
    }

    /// Where the list of servers itself was moved, for a move given in rows: a browsed server's pages stand between them. nil: what was
    /// moved is no server.
    public static func move(from rows: IndexSet, to row: Int, in all: [ServerRow]) -> (from: IndexSet, to: Int)? {
        guard !rows.isEmpty, rows.allSatisfy({ all.indices.contains($0) && all[$0].isServer }), (0...all.count).contains(row) else { return nil }
        func position(_ row: Int) -> Int { all[..<row].count(where: \.isServer) }
        return (IndexSet(rows.map(position)), position(row))
    }
}

/// The switcher's list while it is open: what was typed, which row the keys are on, and whose pages are unfolded. It starts on the
/// current server and changes nothing about it.
public struct ServerChoices: Equatable, Sendable {
    public struct Server: Equatable, Sendable {
        public var id: NodeID
        public var name: String
        public var address: String
        public var sections: [NodeSection]

        public init(id: NodeID, name: String, address: String, sections: [NodeSection] = NodeSection.allCases) {
            (self.id, self.name, self.address, self.sections) = (id, name, address, sections)
        }
    }

    public private(set) var servers: [Server]
    public private(set) var browsed: NodeID?
    public private(set) var chosen: ServerRow?
    public var typed = "" {
        didSet { if typed != oldValue { settle(onFirst: !typed.isEmpty) } }
    }

    public init(_ servers: [Server] = [], current: NodeID? = nil) {
        self.servers = servers
        chosen = current.map(ServerRow.server)
        settle()
    }

    /// The listed servers in their own order, by every word typed in the name or the address.
    public var rows: [ServerRow] {
        let words = typed.split(whereSeparator: \.isWhitespace)
        let found = servers.filter { server in
            words.allSatisfy { server.name.localizedStandardContains($0) || server.address.localizedStandardContains($0) }
        }
        return ServerRow.list(found.map(\.id), browsed: browsed) { id in found.first { $0.id == id }?.sections ?? [] }
    }

    /// The servers changed while the list is open. What was pointed at stays, or nothing is: no other server slips under the key.
    public mutating func take(_ servers: [Server]) {
        guard servers != self.servers else { return }
        self.servers = servers
        if let browsed, !servers.contains(where: { $0.id == browsed }) { self.browsed = nil }
        if let chosen, !rows.contains(chosen) {
            let server = ServerRow.server(chosen.server)
            self.chosen = rows.contains(server) ? server : nil
        }
    }

    public mutating func move(by step: Int) {
        let rows = rows
        guard !rows.isEmpty else { return }
        guard let at = chosen.flatMap(rows.firstIndex(of:)) else { return chosen = step > 0 ? rows.first : rows.last }
        chosen = rows[min(max(at + step, 0), rows.count - 1)]
    }

    public mutating func point(at row: ServerRow) {
        if rows.contains(row) { chosen = row }
    }

    public mutating func browse(_ server: NodeID, _ unfolded: Bool = true) {
        browsed = unfolded ? server : browsed == server ? nil : browsed
        settle()
    }

    /// What a key does where the list stands; what only changes the list is done. nil: the key is the field's.
    public mutating func step(_ key: ServerNavigation.Key) -> ServerNavigation.Step? {
        guard let step = chosen?.step(key, browsed: browsed) else { return nil }
        switch step {
        case .browse(let server, let unfolded): browse(server, unfolded)
        case .stand(let row): chosen = row
        case .enter, .openSwitcher: break
        }
        return step
    }

    /// Something that is there is chosen; `onFirst`: the best of what was found.
    private mutating func settle(onFirst: Bool = false) {
        let rows = rows
        if let chosen, rows.contains(chosen) { return }
        let server = chosen.map { ServerRow.server($0.server) }
        chosen = !onFirst && server.map(rows.contains) == true ? server : rows.first
    }
}
