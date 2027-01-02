import CoreGraphics

/// How wide a table's column may be.
nonisolated struct ColumnWidth: Hashable, Sendable {
    var min: CGFloat
    var ideal: CGFloat
    var max: CGFloat?

    init(_ min: CGFloat, _ ideal: CGFloat, max: CGFloat? = nil) { (self.min, self.ideal, self.max) = (min, ideal, max) }
}

/// A table's columns, and which of them give way where it is too narrow for all of them at their narrowest. What such a column says
/// then stands on a second line of a column that stays, or in the row's details: the table's view sees to that.
nonisolated protocol TableColumnSet: CaseIterable, Hashable, Sendable {
    var width: ColumnWidth { get }
    /// What matters least first. The others always stay.
    static var givingWay: [Self] { get }
    /// Whether the table scrolls its own rows, and so may have a scroll bar at its side.
    static var scrollsRows: Bool { get }
}

nonisolated extension TableColumnSet {
    static var scrollsRows: Bool { true }

    /// What `columns` need at their narrowest: each with the gap AppKit keeps beside it, between an inset table's edges.
    static func leastWidth(of columns: some Collection<Self>) -> CGFloat {
        columns.reduce(15 + (scrollsRows ? 17 : 0)) { $0 + $1.width.min + 17 }
    }

    /// The ones a table this wide has room for.
    static func shown(in room: CGFloat, of columns: some Collection<Self>) -> Set<Self> {
        var shown = Set(columns)
        for column in givingWay where leastWidth(of: shown) > room { shown.remove(column) }
        return shown
    }

    static func shown(in room: CGFloat) -> Set<Self> { shown(in: room, of: Array(allCases)) }
}

nonisolated enum ShareColumn: TableColumnSet {
    case link, vault, gives, state, expires, downloads, lastAccess, created

    /// The expiry goes under the state; the rest is in the inspector.
    static let givingWay: [Self] = [.created, .lastAccess, .expires, .downloads]

    var width: ColumnWidth {
        switch self {
        case .link: .init(162, 202)
        case .vault: .init(84, 96)
        case .gives: .init(136, 150)
        case .state: .init(100, 120)
        case .expires: .init(90, 112)
        case .downloads: .init(112, 146)
        case .lastAccess: .init(90, 112)
        case .created: .init(100, 124)
        }
    }
}

nonisolated enum CredentialColumn: TableColumnSet {
    case name, provider, endpoint, region, signIn, usedBy, added

    /// The region goes under the endpoint, the access key under the name: there is no inspector here.
    static let givingWay: [Self] = [.region, .signIn]

    var width: ColumnWidth {
        switch self {
        case .name: .init(170, 246)
        case .provider: .init(112, 168)
        case .endpoint: .init(134, 246)
        case .region: .init(68, 100)
        case .signIn: .init(100, 124)
        case .usedBy: .init(90, 156)
        case .added: .init(90, 124)
        }
    }
}

nonisolated enum VaultColumn: TableColumnSet {
    case name, storage, owner, usage, status, finder, created

    /// All three are in the inspector, and the glyph tells a bucket from a disk.
    static let givingWay: [Self] = [.created, .owner, .storage]

    var width: ColumnWidth {
        switch self {
        case .name: .init(202, 268)
        case .storage: .init(90, 146)
        case .owner: .init(78, 168)
        case .usage: .init(124, 168)
        case .status: .init(104, 116)
        case .finder: .init(60, 64, max: 64)
        case .created: .init(108, 124)
        }
    }
}

nonisolated enum MirrorColumn: TableColumnSet {
    case vault, server, role, state, pending, confirmed, link

    /// The first two go under the vault's name, the last one under the link's state. What the state means needs the room most.
    static let givingWay: [Self] = [.server, .role, .confirmed]
    /// Its page scrolls.
    static let scrollsRows = false

    var width: ColumnWidth {
        switch self {
        case .vault: .init(156, 212)
        case .server: .init(112, 146, max: 224)
        case .role: .init(124, 130, max: 146)
        case .state: .init(236, 380)
        case .pending: .init(60, 80, max: 100)
        case .confirmed: .init(100, 156, max: 202)
        case .link: .init(110, 124, max: 156)
        }
    }
}

nonisolated enum UserColumn: TableColumnSet {
    case name, email, role, status, lastLogin, created

    /// The address goes under the name; the others are in the inspector.
    static let givingWay: [Self] = [.created, .email, .lastLogin]

    var width: ColumnWidth {
        switch self {
        case .name: .init(230, 268)
        case .email: .init(134, 224)
        case .role: .init(100, 146)
        case .status: .init(78, 100)
        case .lastLogin: .init(90, 112)
        case .created: .init(100, 124)
        }
    }
}

nonisolated enum DeviceColumn: TableColumnSet {
    case name, owner, platform, appVersion, paired, lastSeen, lastIP, deviceID

    /// The ID goes under the name, the version under the platform, the address under when it was last seen: there is no inspector here.
    static let givingWay: [Self] = [.deviceID, .appVersion, .lastIP]
    /// Its page scrolls.
    static let scrollsRows = false

    var width: ColumnWidth {
        switch self {
        case .name: .init(236, 336)
        case .owner: .init(78, 124)
        case .platform: .init(68, 90)
        case .appVersion: .init(78, 100)
        case .paired: .init(78, 112)
        // An address keeps its last figures.
        case .lastSeen: .init(104, 112)
        case .lastIP: .init(104, 124)
        case .deviceID: .init(112, 134)
        }
    }
}
