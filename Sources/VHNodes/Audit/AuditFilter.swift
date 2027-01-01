public import Foundation
public import VHContract

/// What an entry of the audit trail is about, by the first words of its action (`auth.login.success`). The server filters by
/// one such prefix at a time.
public struct AuditKind: Hashable, Sendable, Identifiable {
    /// The prefix the server is asked for.
    public let prefix: String
    public let title: String
    public let symbol: String

    public var id: String { prefix }

    private init(_ prefix: String, _ title: String, _ symbol: String) {
        (self.prefix, self.title, self.symbol) = (prefix, title, symbol)
    }

    /// As the filter lists them: what people look for first, then the server's own business.
    public static let all: [AuditKind] = [
        .init("auth.", "Sign-in and identity", "person.badge.key"),
        .init("ops.", "Administration", "gearshape"),
        .init("rbac.", "Roles and groups", "person.2"),
        .init("fs.", "Files", "folder"),
        .init("http", "Web transfers", "arrow.up.arrow.down"),
        .init("share.", "Share links", "link"),
        .init("vault.", "Vaults", "lock.rectangle.stack"),
        .init("keys.", "Key backups", "key.horizontal"),
        .init("device.", "Devices", "laptopcomputer.and.iphone"),
        .init("connector.", "Connected apps", "app.connected.to.app.below.fill"),
        .init("s3.", "S3 gateway", "server.rack"),
        .init("lockbox.", "Lockboxes", "lock.shield"),
        .init("sync.", "Sync", "arrow.triangle.2.circlepath"),
        .init("recovery", "Recovery", "clock.arrow.circlepath"),
        .init("trash", "Trash", "trash"),
        .init("mirror.", "Mirrors", "rectangle.on.rectangle"),
        .init("opaque.", "Opaque copies", "square.on.square.dashed"),
        .init("peer.", "Linked servers", "point.3.connected.trianglepath.dotted"),
        .init("cloud.", "Vaulthalla Cloud", "cloud"),
        .init("health.", "Health findings", "stethoscope"),
        .init("email.", "Email", "envelope"),
        .init("config", "Configuration file", "doc.badge.gearshape"),
        .init("secrets.", "Server secrets", "key.viewfinder"),
        .init("audit.", "The audit trail", "list.bullet.rectangle"),
    ]

    /// Anything a newer server records that this build has no word for.
    public static let other = AuditKind("", "Something else", "circle.dashed")

    public static func of(action: String) -> AuditKind {
        all.first { action.hasPrefix($0.prefix) || action + "." == $0.prefix } ?? other
    }
}

/// How what was recorded ended, in the server's four words.
public typealias AuditOutcomeFilter = Ws.Audit.List.Payload.Outcome

/// When the entries are from.
public enum AuditPeriod: Hashable, Sendable {
    case any
    case day, week, month
    /// Whole days, the last one included, in either order.
    case days(Date, Date)

    /// `picked`: when the person chose it. The start stays put while they read, so the list is not asked for anew all the time.
    func bounds(picked: Date, calendar: Calendar) -> (since: Date?, until: Date?) {
        switch self {
        case .any: (nil, nil)
        case .day: (picked.addingTimeInterval(-86_400), nil)
        case .week: (picked.addingTimeInterval(-7 * 86_400), nil)
        case .month: (picked.addingTimeInterval(-30 * 86_400), nil)
        case .days(let one, let other):
            (calendar.startOfDay(for: min(one, other)),
             calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: max(one, other))))
        }
    }
}

/// What the person asked to see. Everything but words in the search field is the server's to filter.
public struct AuditFilter: Hashable, Sendable {
    public var person: Int64?
    public var kind: AuditKind?
    public var vault: Int64?
    public var outcome: AuditOutcomeFilter?
    public private(set) var period = AuditPeriod.any
    public private(set) var picked = Date.distantPast
    public var search = ""

    public init() {}

    public mutating func setPeriod(_ period: AuditPeriod, now: Date = .now) {
        (self.period, picked) = (period, now)
    }

    /// Whether the server leaves anything out.
    public var isNarrowed: Bool { person != nil || kind != nil || vault != nil || outcome != nil || period != .any || code != nil }

    public mutating func clear() { self = AuditFilter() }

    private var text: String { search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// The start of an action typed into the search field ("auth.login"): the server finds those.
    public var code: String? {
        guard text.contains("."), text.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }) else { return nil }
        let kind = AuditKind.of(action: text)
        return kind.prefix.hasSuffix(".") && text.hasPrefix(kind.prefix) ? text : nil
    }

    /// The words an entry must have, all of them. The server can't search by words: these look through what is loaded.
    public var words: [String] { code == nil ? text.split(whereSeparator: \.isWhitespace).map(String.init) : [] }

    /// Newest first, `limit` at a time. The default sends nothing that wasn't asked for.
    public func request(before: Int64? = nil, limit: Int64 = AuditTrail.pageSize, calendar: Calendar = .current)
        -> Ws.Audit.List.Payload {
        let (since, until) = bounds(calendar: calendar)
        return .init(beforeSeq: before.map { .value($0) }, sinceUs: since.map { .value($0) }, untilUs: until.map { .value($0) },
                     action: (code ?? kind?.prefix).map { .value($0) }, actorID: person.map { .value($0) },
                     vaultID: vault.map { .value($0) }, outcome: outcome.map { .value($0) }, limit: limit)
    }

    /// An export knows only the time.
    public func export(calendar: Calendar = .current) -> Ws.Audit.Export.Payload {
        let (since, until) = bounds(calendar: calendar)
        return .init(sinceUs: since.map { .value($0) }, untilUs: until.map { .value($0) })
    }

    private func bounds(calendar: Calendar) -> (Int64?, Int64?) {
        let (since, until) = period.bounds(picked: picked, calendar: calendar)
        func micros(_ date: Date?) -> Int64? { date.map { Int64(max(0, $0.timeIntervalSince1970) * 1_000_000) } }
        return (micros(since), micros(until))
    }
}
