import Foundation

/// Something that just happened, shown once where it happened: a pulse along a link or a flare at a node, in the state's
/// colour with its shape, then calm again. The state itself is the scene's to say (``FlowScene``); an event only draws the
/// eye to the moment it changed.
public struct FlowEvent: Sendable, Hashable {
    /// Lower is more urgent: it goes first, and stays when there is too much.
    public enum Kind: Int, Sendable, Hashable, CaseIterable {
        /// A server can't be reached any more: a dotted ring that opens and goes dark.
        case lost
        /// A sync left files behind: the light breaks off half way, at a cross.
        case failed
        /// An error was reported: a broken ring with a cross.
        case alarmed
        /// A sync stands still: the light stops half way, at two bars.
        case stalled
        /// A warning was reported: a triangle.
        case warned
        /// A server is back: a ring that closes in on it.
        case found
        /// A finding is gone: a check.
        case cleared
        /// A sync is through: the light arrives, and a check.
        case finished
        /// A sync began: an arrowhead that runs the way the files go.
        case started
    }

    public enum Place: Sendable, Hashable {
        case node(FlowNode.ID)
        case link(FlowLink.ID)
    }

    public var kind: Kind
    public var place: Place
    /// The way the files went on a link: from `to` to `from`, as a download does.
    public var isInward: Bool
    /// Where it shows when its place isn't drawn (a vault folded into its server), nearest first. Several of one kind that
    /// share the last of these become one there.
    public var homes: [FlowNode.ID]

    public init(_ kind: Kind, at place: Place, isInward: Bool = false, homes: [FlowNode.ID] = []) {
        self.kind = kind
        self.place = place
        self.isInward = isInward
        self.homes = homes
    }
}

/// What happened and waits to be shown. A few at a time, one per place, the most urgent first; many of one kind on the same
/// server are one; the latest word about a place replaces the ones before it; and what waited too long isn't news any more.
struct FlowEventQueue: Sendable {
    struct Playing: Sendable, Equatable {
        var event: FlowEvent
        /// How many it stands for.
        var count = 1
        var age = 0.0
    }

    /// At most this many at once, and so much between two beginnings.
    static let atOnce = 3, stagger = 0.24
    /// The longest something waits, and how many may.
    static let patience = 6.0, room = 8
    /// From this many of one kind on one server on, they are one.
    static let crowd = 3

    private(set) var playing: [Playing] = []
    private(set) var waiting: [Playing] = []
    /// Nothing moves (Reduce Motion): what happened stands beside its place until ``clear()``.
    private(set) var isResting = false
    private var sinceLast = Self.stagger
    /// Nothing gets older than this (pictures of one moment).
    var hold = Double.infinity

    var isEmpty: Bool { playing.isEmpty && waiting.isEmpty }
    var places: Set<FlowEvent.Place> { Set((playing + waiting).map(\.event.place)) }

    /// Seconds from the first light to calm.
    static func length(_ event: FlowEvent) -> Double { if case .link = event.place { 2.3 } else { 1.7 } }

    mutating func add(_ events: [FlowEvent]) {
        for event in events {
            waiting.removeAll { $0.event.place == event.place }
            waiting.append(Playing(event: event))
        }
        merge()
        waiting = waiting.enumerated().sorted { ($0.element.event.kind.rawValue, $0.offset) < ($1.element.event.kind.rawValue, $1.offset) }.map(\.element)
        waiting = Array(waiting.prefix(Self.room))
    }

    private mutating func merge() {
        struct Key: Hashable { var kind: FlowEvent.Kind, home: FlowNode.ID }
        func key(_ one: Playing) -> Key? { one.event.homes.last.map { Key(kind: one.event.kind, home: $0) } }
        let groups = Dictionary(grouping: waiting, by: key)
        for (key, group) in groups {
            guard let key, group.reduce(0, { $0 + $1.count }) >= Self.crowd, group.count > 1, let first = waiting.firstIndex(where: { group.contains($0) }) else { continue }
            let all = Playing(event: FlowEvent(key.kind, at: .node(key.home), homes: [key.home]), count: group.reduce(0) { $0 + $1.count })
            waiting[first] = all
            waiting.removeAll { one in one != all && group.contains(one) }
        }
    }

    /// True when another set of events is on its way than before.
    @discardableResult
    mutating func step(_ dt: Double) -> Bool {
        if isResting { clear(); return true }
        guard !isEmpty else { sinceLast += dt; return false }
        let before = playing.count + waiting.count
        for i in playing.indices { playing[i].age = min(playing[i].age + dt, hold) }
        playing.removeAll { $0.age >= Self.length($0.event) }
        for i in waiting.indices { waiting[i].age += dt }
        waiting.removeAll { $0.age > Self.patience }
        sinceLast += dt
        while playing.count < Self.atOnce, sinceLast >= Self.stagger,
              let next = waiting.firstIndex(where: { one in !playing.contains { $0.event.place == one.event.place } }) {
            var one = waiting.remove(at: next)
            one.age = 0
            playing.append(one)
            sinceLast = 0
        }
        return before != playing.count + waiting.count
    }

    /// Everything at once, at rest: for a picture that holds still.
    mutating func rest() {
        guard !isEmpty else { return }
        for one in waiting where !playing.contains(where: { $0.event.place == one.event.place }) { playing.append(one) }
        waiting = []
        isResting = true
    }

    /// Drops what has no place to show, or sends it to the nearest home that is there.
    mutating func settle(where isThere: (FlowEvent.Place) -> Bool) {
        func placed(_ one: Playing) -> Playing? {
            if isThere(one.event.place) { return one }
            guard let home = one.event.homes.first(where: { isThere(.node($0)) }) else { return nil }
            var moved = one
            moved.event.place = .node(home)
            return moved
        }
        playing = playing.compactMap(placed)
    }

    mutating func clear() {
        playing = []
        waiting = []
        isResting = false
        sinceLast = Self.stagger
    }
}
