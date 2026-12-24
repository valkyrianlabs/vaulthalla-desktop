public import VHContract
import Foundation

/// The kinds of email a node sends the people who run it (`operator_emails`).
public enum EmailKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case alerts
    case weekly
    case security

    public var id: Self { self }

    public var title: String {
        switch self {
        case .alerts: "Alerts"
        case .weekly: "Weekly recap"
        case .security: "Security"
        }
    }

    /// What it is and, for the recap, when it comes.
    public func summary(_ config: WsModel.OperatorEmailsConfig) -> String {
        switch self {
        case .alerts: return "Health and budget problems, and when they clear."
        case .weekly:
            let digest = config.weeklyDigest
            let hour = digest.hourLocal < 10 ? "0\(digest.hourLocal)" : "\(digest.hourLocal)"
            return "What happened on the server, \(digest.weekday.capitalized)s at \(hour):00 (\(digest.timezone))."
        case .security: return "Changed admin roles, recovery sign-ins and other security events."
        }
    }
}

/// Who gets which kind, and which kinds are sent at all.
public struct EmailRecipients: Hashable, Sendable {
    public struct Row: Identifiable, Hashable, Sendable {
        public let address: String
        public var kinds: Set<EmailKind>

        public var id: String { address }
    }

    public var enabled: Bool
    public var sent: Set<EmailKind>
    public private(set) var rows: [Row] = []

    private let original: WsModel.OperatorEmailsConfig

    public init(_ config: WsModel.OperatorEmailsConfig) {
        original = config
        enabled = config.enabled
        sent = Self.sent(config)
        for kind in EmailKind.allCases {
            for address in Self.list(config, kind) {
                if let index = index(of: address) { rows[index].kinds.insert(kind) }
                else { rows.append(Row(address: address, kinds: [kind])) }
            }
        }
    }

    private static func sent(_ config: WsModel.OperatorEmailsConfig) -> Set<EmailKind> {
        Set([(EmailKind.alerts, config.alerting.enabled), (.weekly, config.weeklyDigest.enabled),
             (.security, config.securityAlerts.enabled)].filter(\.1).map(\.0))
    }

    private static func list(_ config: WsModel.OperatorEmailsConfig, _ kind: EmailKind) -> [String] {
        switch kind {
        case .alerts: config.recipients.alerts
        case .weekly: config.recipients.weekly
        case .security: config.recipients.security
        }
    }

    private func index(of address: String) -> Int? {
        rows.firstIndex { $0.address.caseInsensitiveCompare(address) == .orderedSame }
    }

    // MARK: Editing

    /// Adds an address that gets everything. Returns why not, in words.
    public mutating func add(_ text: String) -> String? {
        let address = EmailAddress.trim(text)
        guard EmailAddress.isValid(address) else { return "Use a full address, such as ops@example.com." }
        guard index(of: address) == nil else { return "This address is on the list already." }
        rows.append(Row(address: address, kinds: Set(EmailKind.allCases)))
        return nil
    }

    public mutating func remove(_ address: String) { rows.removeAll { $0.address == address } }

    public mutating func set(_ kind: EmailKind, _ on: Bool, for address: String) {
        guard let index = index(of: address) else { return }
        if on { rows[index].kinds.insert(kind) } else { rows[index].kinds.remove(kind) }
    }

    public func addresses(for kind: EmailKind) -> [String] { rows.filter { $0.kinds.contains(kind) }.map(\.address) }

    // MARK: Request

    /// Only what differs; nil when nothing does.
    public var patch: WsModel.OperatorEmailsConfig.Patch? {
        var patch = WsModel.OperatorEmailsConfig.Patch()
        if enabled != original.enabled { patch.enabled = enabled }
        var to = WsModel.OperatorEmailRecipientsConfig.Patch()
        for kind in EmailKind.allCases {
            let now = addresses(for: kind)
            guard Set(now) != Set(Self.list(original, kind)) else { continue }
            switch kind {
            case .alerts: to.alerts = now
            case .weekly: to.weekly = now
            case .security: to.security = now
            }
        }
        if to != .init() { patch.recipients = to }
        for kind in sent.symmetricDifference(Self.sent(original)) {
            let on = sent.contains(kind)
            switch kind {
            case .alerts: patch.alerting = .init(enabled: on)
            case .weekly: patch.weeklyDigest = .init(enabled: on)
            case .security: patch.securityAlerts = .init(enabled: on)
            }
        }
        return patch == .init() ? nil : patch
    }
}
