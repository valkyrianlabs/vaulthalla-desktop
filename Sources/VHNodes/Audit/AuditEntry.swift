public import Foundation
import VHCore
public import VHContract

/// What the numbers in the trail are called, as far as this viewer may know.
public struct AuditNames: Equatable, Sendable {
    public var vaults: [Int64: String]
    public var people: [Int64: String]
    /// By the first sixteen digits of a device's key, which is how the trail names it.
    public var devices: [String: String]

    public init(vaults: [Int64: String] = [:], people: [Int64: String] = [:], devices: [String: String] = [:]) {
        (self.vaults, self.people, self.devices) = (vaults, people, devices)
    }

    public init(vaults: [WsModel.Vault], people: [WsModel.UserSummary], devices: [WsModel.Device]) {
        func named<Key: Hashable>(_ pairs: [(Key, String)]) -> [Key: String] {
            Dictionary(pairs.filter { !$0.1.isEmpty }, uniquingKeysWith: { first, _ in first })
        }
        self.init(vaults: named(vaults.map { ($0.id, $0.name) }), people: named(people.map { ($0.id, AccountNames.display($0.name, homeNode: $0.homeNode)) }),
                  devices: named(devices.flatMap { device in
                      [device.deviceID, device.previousDeviceID].compactMap(\.self).map { (String($0.prefix(16)), device.name) }
                  }))
    }
}

/// How an entry ended. A word this build doesn't know is shown as it is.
public enum AuditOutcome: Hashable, Sendable {
    case succeeded, failed, refused, noted
    case other(String)

    public init(_ word: String) {
        self = switch word {
        case "success": .succeeded
        case "failure": .failed
        case "denied": .refused
        case "info": .noted
        default: .other(word)
        }
    }

    public var title: String {
        switch self {
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .refused: "Refused"
        case .noted: "Noted"
        case .other(let word): AuditWords.label(word)
        }
    }
}

/// One entry of the trail, as a person reads it. The sentence is the server's own with its numbers named: nothing here says more
/// than was recorded.
public struct AuditEntry: Identifiable, Hashable, Sendable {
    /// A field of what the entry says in detail.
    public struct Detail: Identifiable, Hashable, Sendable {
        public var id: String
        public var label: String
        public var value: String
    }

    public let id: Int64
    /// "cooper moved item 4127 in vault “Family Photos”"
    public let sentence: String
    /// Who did it; nil where the entry doesn't say.
    public let who: String?
    public let kind: AuditKind
    /// `auth.login.success`
    public let action: String
    public let outcome: AuditOutcome
    public let at: Date
    /// "Cooper's MacBook Pro"; nil where the entry doesn't say.
    public let origin: String?
    public let vault: String?
    public let personID: Int64?
    /// The account it was done to, where that is another one.
    public let subjectID: Int64?
    public let vaultID: Int64?
    public let itemID: Int64?
    /// The health finding it is about.
    public let finding: String?
    public let details: [Detail]
    /// The server's line as recorded.
    public let recorded: String
    public let level: String
    public let hash: String
    public let previousHash: String

    public init(_ event: WsModel.AuditEvent, names: AuditNames = .init(), locale: Locale = .current, calendar: Calendar = .current) {
        let fields = (try? JSONDecoder().decode(JSONValue.self, from: Data(event.details.utf8))) ?? .null
        let who = event.actor.isEmpty ? event.actorID.map { names.people[$0] ?? "User \($0)" } : event.actor
        id = event.seq
        self.who = who
        kind = .of(action: event.action)
        action = event.action
        outcome = .init(event.outcome)
        at = Date(timeIntervalSince1970: TimeInterval(event.occurredUs) / 1_000_000)
        sentence = AuditWords.sentence(event, who: who, names: names)
        origin = AuditWords.origin(event.origin, names: names) ?? fields["ip"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        vaultID = event.vaultID ?? fields["vault_id"]?.integerValue
        vault = vaultID.map { names.vaults[$0] ?? "Vault \($0)" }
        personID = event.actorID
        let subject = fields["target_id"]?.integerValue ?? fields["user_id"]?.integerValue
        subjectID = subject == event.actorID ? nil : subject
        itemID = event.entryID
        finding = event.action.hasPrefix("health.finding.") ? fields["class"]?.stringValue.map {
            HealthFindings.key($0, fields["subject"]?.stringValue ?? "")
        } : nil
        details = AuditWords.details(fields, locale: locale, calendar: calendar).map { detail in
            // With the name beside the number, where this viewer may know it.
            let known = detail.id.hasSuffix("user_id") ? names.people : detail.id.hasSuffix("vault_id") ? names.vaults : [:]
            guard let name = Int64(detail.value).flatMap({ known[$0] }) else { return detail }
            return .init(id: detail.id, label: detail.label, value: "\(name) (number \(detail.value))")
        }
        recorded = AuditWords.withoutSecrets(event.message)
        level = event.level
        (hash, previousHash) = (event.hash, event.prevHash)
    }

    /// Whether every one of these (lowercase) words is somewhere in it.
    public func has(_ words: [String]) -> Bool {
        guard !words.isEmpty else { return true }
        let text = [sentence, recorded, who, action, origin, vault, kind.title, outcome.title].compactMap(\.self).joined(separator: "\n").lowercased()
        return words.allSatisfy(text.contains)
    }
}

public enum AuditWords {
    // MARK: The sentence

    static func sentence(_ event: WsModel.AuditEvent, who: String?, names: AuditNames) -> String {
        var text = withoutTag(withoutSecrets(event.message), action: event.action)
        // A file is named by its number only, and here "entry" is the trail's own word.
        text = text.replacing(/\bfolder entry (\d+)/) { "folder \($0.1)" }
            .replacing(/\bfolder entry \?/, with: "a folder")
            .replacing(/\bentry (\d+)/) { "item \($0.1)" }
            .replacing(/\bentry \?/, with: "an item")
        text = text.replacing(/\buser=(\d+)/) { "by user \($0.1)" }.replacing(/\bvault=(\d+)/) { "in vault \($0.1)" }
        text = text.replacing(/\b([Uu]ser) (\d+)\b/) { match in
            Int64(match.2).flatMap { names.people[$0] } ?? String(match.0)
        }
        text = text.replacing(/\b([Vv]ault) (\d+)\b( \('([^']*)'\))?/) { match in
            let name = Int64(match.2).flatMap { names.vaults[$0] } ?? match.4.map(String.init)
            return name.map { "\(match.1) “\($0)”" } ?? String(match.0)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = "\(AuditKind.of(action: event.action).title): \(event.action)" }
        if let who, !text.contains(who) { text += ", by \(who)" }
        return capitalized(text, who: who)
    }

    /// Without the part of the server that wrote it: "[ops::users] ", or "vh fs get: " where the action was read from that.
    static func withoutTag(_ message: String, action: String) -> String {
        if message.hasPrefix("["), let end = message.firstIndex(of: "]") {
            return String(message[message.index(after: end)...].drop(while: \.isWhitespace))
        }
        guard let colon = message.firstIndex(of: ":") else { return message }
        let tag = message[..<colon].lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: ".")
        return tag == action ? String(message[message.index(after: colon)...].drop(while: \.isWhitespace)) : message
    }

    /// A name at the start stays as it is written: only words known not to be one get a capital.
    private static func capitalized(_ text: String, who: String?) -> String {
        let first = text.prefix { $0.isLetter || $0 == "-" }
        guard !first.isEmpty, who.map({ !text.hasPrefix($0) }) ?? true, openers.contains(String(first)) else { return text }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private static let openers: Set<String> = [
        "a", "accepted", "an", "asked", "attach", "bucket", "device", "download", "ended", "grant", "holds", "installed", "linked", "new",
        "pricing", "refused", "replacing", "restore", "second", "server", "service", "sharing", "sign-in", "signed", "the", "this", "trash",
        "upload", "user", "vault",
    ]

    // MARK: Where from

    /// "device 3f9a1c2e5b7d0a46 mcp scope read", "connector 1c0de5ee scope read".
    static func origin(_ origin: String, names: AuditNames) -> String? {
        var parts = origin.split(separator: " ").map(String.init)
        guard parts.count >= 2, ["device", "connector"].contains(parts[0]) else { return origin.isEmpty ? nil : withoutSecrets(origin) }
        let (type, id) = (parts[0], parts[1])
        parts.removeFirst(2)
        var text = type == "connector" ? "Connected app \(id)" : names.devices[id] ?? (id == "?" ? "A paired device" : "Paired device \(id)")
        if parts.first == "mcp" {
            text += ", through an AI app"
            parts.removeFirst()
        }
        if parts.first == "scope", parts.count > 1 {
            text += ", limited to \(parts[1])"
            parts.removeFirst(2)
        }
        return ([text] + parts).joined(separator: " ")
    }

    // MARK: Details

    static let hidden = "Not shown: this could be a secret"

    static func details(_ fields: JSONValue, locale: Locale, calendar: Calendar) -> [AuditEntry.Detail] {
        func flat(_ value: JSONValue, _ path: [String]) -> [AuditEntry.Detail] {
            if case .object(let object) = value, !path.contains(where: isSecret) {
                return object.keys.sorted().flatMap { key in object[key].map { flat($0, path + [key]) } ?? [] }
            }
            guard let key = path.last else { return [] }
            return [.init(id: path.joined(separator: "."), label: path.map(label).joined(separator: " · "),
                          value: path.contains(where: isSecret) && holdsText(value) ? hidden : text(value, key: key, locale: locale, calendar: calendar))]
        }
        return flat(fields, [])
    }

    private static let labels = [
        "aal": "Assurance level", "amr": "Ways it was proved", "class": "Finding", "ip": "Address", "url": "Address", "id": "Number",
        "spki": "Key fingerprint", "ttl_seconds": "Good for", "mfa": "Second factor",
    ]

    /// "sessions_revoked" as "Sessions revoked".
    public static func label(_ key: String) -> String {
        if let label = labels[key] { return label }
        var words = key.split { $0 == "_" || $0 == "-" || $0 == "." }.map(String.init)
        if words.count > 1, ["id", "us", "bytes", "seconds"].contains(words.last) { words.removeLast() }
        let text = words.joined(separator: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private static func holdsText(_ value: JSONValue) -> Bool {
        switch value {
        case .null, .bool: false
        // A count ("tokens": 2) is no secret, a number beside a name that says so (a one-time code) may be.
        case .integer(let number): number >= 10_000
        case .number, .string, .array, .object: true
        }
    }

    private static func text(_ value: JSONValue, key: String, locale: Locale, calendar: Calendar) -> String {
        switch value {
        case .null: return "None"
        case .bool(let value): return value ? "Yes" : "No"
        case .number(let value): return value.formatted(.number.precision(.fractionLength(0...3)).locale(locale))
        case .string(let value): return value.isEmpty ? "None" : withoutSecrets(value)
        case .array(let list):
            return list.isEmpty ? "None" : list.map { text($0, key: key, locale: locale, calendar: calendar) }.joined(separator: ", ")
        case .object(let object):
            return object.keys.sorted().map { inner in
                let held = object[inner] ?? .null
                let said = isSecret(inner) && holdsText(held) ? hidden : text(held, key: inner, locale: locale, calendar: calendar)
                return "\(label(inner)): \(said)"
            }.joined(separator: ", ")
        case .integer(let value):
            if value > 1_000_000_000, key.hasSuffix("_at") || key.hasSuffix("until") || key.hasSuffix("_us") {
                let seconds = value > 100_000_000_000_000 ? value / 1_000_000 : value
                return moment(Date(timeIntervalSince1970: TimeInterval(seconds)), locale: locale, calendar: calendar)
            }
            if key == "bytes" || key.hasSuffix("_bytes") { return ByteSize.text(value, locale: locale) }
            if key.hasSuffix("_seconds") { return FindingWords.duration(value) }
            // Numbers that name something are not written with separators.
            return key == "id" || key.hasSuffix("_id") || key.hasSuffix("seq") ? String(value) : value.formatted(.number.locale(locale))
        }
    }

    // MARK: Secrets

    /// The server records none. Should one ever get in, it doesn't get out here.
    static func isSecret(_ key: String) -> Bool {
        let parts = Set(key.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return !parts.isDisjoint(with: ["password", "passwd", "passphrase", "secret", "token", "tokens", "otp", "pin", "cookie", "jwt", "bearer", "authorization", "credential_secret", "mnemonic", "seed"])
            || key.lowercased().contains("private_key") || key.lowercased().contains("recovery_code")
    }

    static func withoutSecrets(_ text: String) -> String {
        text.replacing(/(?i)\b(\w*(?:password|passphrase|secret|token|private_key|recovery_code|jwt))\s*=\s*("[^"]*"|'[^']*'|[^\s,;&]+)/) {
            "\($0.1)=(not shown)"
        }
        .replacing(/(?i)\b(bearer) [A-Za-z0-9._~+\/=-]{8,}/) { "\($0.1) (not shown)" }
    }

    // MARK: Time

    /// "Today, 2:02 PM", "Yesterday, 9:14 AM", "Dec 3, 9:14 AM", "Dec 3, 2025, 9:14 AM".
    public static func when(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        func styled(_ style: Date.FormatStyle) -> String {
            var style = style
            (style.calendar, style.timeZone) = (calendar, calendar.timeZone)
            return date.formatted(style)
        }
        let time = styled(.init(date: .omitted, time: .shortened, locale: locale))
        if calendar.isDate(date, inSameDayAs: now) { return "Today, \(time)" }
        if let before = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: before) { return "Yesterday, \(time)" }
        let day = Date.FormatStyle(locale: locale).month(.abbreviated).day()
        return "\(styled(calendar.isDate(date, equalTo: now, toGranularity: .year) ? day : day.year())), \(time)"
    }

    /// To the second, with the time zone.
    public static func moment(_ date: Date, locale: Locale = .current, calendar: Calendar = .current) -> String {
        var style = Date.FormatStyle(locale: locale).year().month(.abbreviated).day().hour().minute(.twoDigits).second(.twoDigits).timeZone()
        (style.calendar, style.timeZone) = (calendar, calendar.timeZone)
        return date.formatted(style)
    }
}

/// What `audit.verify` said, in words.
public struct AuditVerdict: Equatable, Sendable {
    public var isIntact: Bool
    public var title: String
    public var text: String
    /// What is wrong, one thing a line.
    public var problems: [String]

    public init(_ answer: WsModel.AuditVerification, locale: Locale = .current) {
        func count(_ number: Int64) -> String { number.formatted(.number.locale(locale)) }
        func plural(_ number: Int64, _ one: String, _ many: String) -> String { "\(count(number)) \(number == 1 ? one : many)" }
        isIntact = answer.ok
        var found: [String] = []
        if let entry = answer.brokenAt {
            let why = answer.problem.isEmpty ? "" : ": \(answer.problem)"
            found.append("Entry \(entry) is the first that fails\(why). Nothing after it was checked.")
        }
        for problem in answer.headProblems {
            found.append(problem.replacing(/^head at event (\d+):\s*/) { "Signature at entry \($0.1): " })
        }
        problems = found
        if answer.ok {
            title = answer.eventsChecked == 0 ? "There is nothing to check yet" : "The trail is intact"
            var said: [String] = []
            if answer.eventsChecked > 0 { said.append("\(plural(answer.eventsChecked, "entry", "entries")) checked") }
            if answer.headsValid > 0 { said.append("\(plural(answer.headsValid, "signature", "signatures")) valid") }
            if answer.eventsChecked > 0, answer.unsignedEvents > 0 { said.append("\(count(answer.unsignedEvents)) not signed yet") }
            text = said.joined(separator: " · ")
        } else {
            title = "The trail was changed or damaged"
            text = "The server’s check failed, so this trail can’t be relied on as proof."
            if problems.isEmpty { problems = [answer.problem.isEmpty ? "The server gave no reason." : answer.problem] }
        }
    }
}
