public import Foundation
public import VHContract
public import VHCore

/// Why a finding was raised (server capability `health.evidence`): the values its rule compared, what it is about, since
/// when, and what can be done. Every field is optional, because an older server sends none of them: what isn't there
/// is not mentioned. The rule and its threshold are the server's; nothing here knows one.
///
/// The fields are read loosely from the answer, so one this build doesn't understand costs that one field, never the
/// findings.
public struct FindingWhy: Sendable, Hashable {
    /// One value a rule compared.
    public struct Evidence: Sendable, Hashable {
        public var rule: String
        public var label: String
        public var metricKey: String?
        public var value: Double?
        /// `count`, `ratio`, `bytes`, `seconds` or `boolean`.
        public var unit: String
        /// `gt`, `gte`, `lt`, `lte` or `eq`.
        public var comparison: String?
        public var threshold: Double?
        public var windowSeconds: Int64?

        public init(rule: String = "", label: String, metricKey: String? = nil, value: Double?, unit: String = "count",
                    comparison: String? = nil, threshold: Double? = nil, windowSeconds: Int64? = nil) {
            self.rule = rule
            self.label = label
            self.metricKey = metricKey
            self.value = value
            self.unit = unit
            self.comparison = comparison
            self.threshold = threshold
            self.windowSeconds = windowSeconds
        }
    }

    /// One thing the finding is about: a vault, a pool, a service.
    public struct Subject: Sendable, Hashable {
        public var kind: String
        public var id: String
        public var name: String?
        public var detail: String?
        public var at: Date?
        /// The one record it is about (`health.drilldown`), where `id` only names its table.
        public var recordID: String?

        public init(kind: String, id: String, name: String? = nil, detail: String? = nil, at: Date? = nil,
                    recordID: String? = nil) {
            self.kind = kind
            self.id = id
            self.name = name
            self.detail = detail
            self.at = at
            self.recordID = recordID
        }

        public var title: String { name ?? (kind == "vault" ? "Vault \(id)" : id) }
        /// The vault it is, when it is one.
        public var vaultID: Int64? { kind == "vault" ? Int64(id) : nil }
        /// The failed operation it is, when the server names it.
        public var operation: OperationReference? {
            kind == "operation" ? recordID.map { OperationReference(source: id, id: $0) } : nil
        }
    }

    public struct Explanation: Sendable, Hashable {
        public var meaning: String?
        public var causes: [String]
        public var steps: [String]

        public init(meaning: String? = nil, causes: [String] = [], steps: [String] = []) {
            self.meaning = meaning
            self.causes = causes
            self.steps = steps
        }

        var isEmpty: Bool { meaning == nil && causes.isEmpty && steps.isEmpty }
    }

    /// A line for a terminal on the server: shown to be copied, never run.
    public struct ShellLine: Sendable, Hashable {
        public var label: String
        public var line: String

        public init(label: String, line: String) {
            self.label = label
            self.line = line
        }
    }

    public var evidence: [Evidence]
    public var subjects: [Subject]
    public var openedAt: Date?
    /// How often it opened in the last 7 days, this time included.
    public var openedOften: Int64?
    public var explanation: Explanation?
    public var shell: [ShellLine]

    public init(evidence: [Evidence] = [], subjects: [Subject] = [], openedAt: Date? = nil, openedOften: Int64? = nil,
                explanation: Explanation? = nil, shell: [ShellLine] = []) {
        self.evidence = evidence
        self.subjects = subjects
        self.openedAt = openedAt
        self.openedOften = openedOften
        self.explanation = explanation
        self.shell = shell
    }

    /// `finding` as the server sent it; `entry` is its class in the catalog, because an explanation belongs to the
    /// class and a server may send it there.
    public init(finding: JSONValue, entry: JSONValue? = nil) {
        evidence = Self.list(finding["evidence"]).compactMap { item in
            guard let label = Self.text(item["label"]) else { return nil }
            return Evidence(rule: Self.text(item["rule"]) ?? "", label: label, metricKey: Self.text(item["metric_key"]),
                            value: Self.number(item["value"]), unit: Self.text(item["unit"]) ?? "count",
                            comparison: Self.text(item["comparison"]), threshold: Self.number(item["threshold"]),
                            windowSeconds: Self.whole(item["window_seconds"]))
        }
        subjects = Self.list(finding["subjects"]).compactMap { item in
            let (id, name) = (Self.text(item["id"]), Self.text(item["name"]))
            guard id != nil || name != nil else { return nil }
            return Subject(kind: Self.text(item["kind"]) ?? "", id: id ?? "", name: name, detail: Self.text(item["detail"]),
                           at: Self.date(item["at"]), recordID: Self.text(item["record_id"]))
        }
        openedAt = Self.date(finding["opened_at"])
        openedOften = Self.whole(finding["opened_count_7d"])
        let told = [finding["explanation"], entry?["explanation"]].compactMap(\.self).first { $0.objectValue != nil }
        let words = Explanation(meaning: Self.text(told?["meaning"]), causes: Self.texts(told?["causes"]),
                                steps: Self.texts(told?["try"]))
        explanation = words.isEmpty ? nil : words
        shell = Self.list(finding["remedies"]).compactMap { item in
            guard item["kind"]?.stringValue == "shell", let line = Self.text(item["shell"]) else { return nil }
            return ShellLine(label: Self.text(item["label"]) ?? "", line: line)
        }
    }

    private static func list(_ value: JSONValue?) -> [JSONValue] {
        (value?.arrayValue ?? []).filter { $0.objectValue != nil }
    }

    private static func text(_ value: JSONValue?) -> String? {
        let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    private static func texts(_ value: JSONValue?) -> [String] { (value?.arrayValue ?? []).compactMap { text($0) } }

    private static func number(_ value: JSONValue?) -> Double? {
        if let yes = value?.boolValue { return yes ? 1 : 0 }
        return value?.doubleValue.flatMap { $0.isFinite ? $0 : nil }
    }

    private static func whole(_ value: JSONValue?) -> Int64? {
        number(value).flatMap { Int64(exactly: $0.rounded()) }
    }

    private static func date(_ value: JSONValue?) -> Date? {
        number(value).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }
}

/// One failed operation or upload: its row, and the table that row is in (`recent_operation_errors[].source`).
public struct OperationReference: Sendable, Hashable {
    public var source: String
    public var id: String

    public init(source: String, id: String) {
        self.source = source
        self.id = id
    }
}

/// `health.findings.list`, with the reasons (``FindingWhy``) read loosely next to it. The one
/// request type the app asks this command with: the query layer keeps an answer by command and payload.
public enum HealthFindingsRead: WsRequest {
    public static let command = Ws.Health.Findings.List.command
    public typealias Payload = Ws.Health.Findings.List.Payload

    public struct Response: Decodable, Hashable, Sendable {
        public var health: WsModel.HealthFindings
        /// By the finding's key (``HealthFindings/key(_:_:)``); one without anything to say is missing.
        public var why: [String: FindingWhy]

        public init(health: WsModel.HealthFindings, why: [String: FindingWhy] = [:]) {
            self.health = health
            self.why = why
        }

        /// What an action answered, which carries neither the reasons nor the catalog: the ones on hand stay.
        public init(health: WsModel.HealthFindings, keeping previous: Response?) {
            self.health = health
            if health.catalog == nil { self.health.catalog = previous?.health.catalog }
            why = previous?.why ?? [:]
        }

        enum CodingKeys: String, CodingKey {
            case health
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let raw = try container.decode(JSONValue.self, forKey: .health)
            // The contract's types take a reason as it should be or not at all, and with it every finding.
            health = try JSONDecoder().decode(WsModel.HealthFindings.self, from: JSONEncoder().encode(Self.withoutReasons(raw)))
            why = [:]
            let entries = Dictionary((raw["catalog"]?.arrayValue ?? []).map { ($0["class"]?.stringValue ?? "", $0) },
                                     uniquingKeysWith: { first, _ in first })
            for finding in raw["findings"]?.arrayValue ?? [] {
                guard let name = finding["class"]?.stringValue else { continue }
                let told = FindingWhy(finding: finding, entry: entries[name])
                if told != FindingWhy() {
                    why[HealthFindings.key(name, finding["subject"]?.stringValue ?? "")] = told
                }
            }
        }

        private static func withoutReasons(_ health: JSONValue) -> JSONValue {
            guard var all = health.objectValue else { return health }
            for list in ["findings", "catalog"] {
                guard let items = all[list]?.arrayValue else { continue }
                all[list] = .array(items.map { item in
                    guard var fields = item.objectValue else { return item }
                    for reason in ["evidence", "subjects", "opened_at", "opened_count_7d", "explanation"] { fields[reason] = nil }
                    return .object(fields)
                })
            }
            return .object(all)
        }
    }
}

extension HealthFindings {
    /// How a finding is told apart from the others: its class, and what it is about when that isn't the whole server.
    public static func key(_ findingClass: String, _ subject: String) -> String {
        subject.isEmpty ? findingClass : "\(findingClass)|\(subject)"
    }
}

/// The words of a finding's reasons. They state what the server measured and nothing else.
public enum FindingWords {
    /// Whole percents, seconds and bytes without decimals that say nothing: "2%", not "2.0%".
    public static func value(_ value: Double, unit: String, locale: Locale = .current) -> String {
        switch unit {
        case "ratio":
            // Small rates keep enough digits not to read as 0%.
            let digits = value != 0 && abs(value) < 0.001 ? 2 : 1
            return value.formatted(.percent.precision(.fractionLength(0...digits)).locale(locale))
        case "bytes": return ByteSize.text(Int64(value.rounded()), locale: locale)
        case "seconds": return duration(Int64(value.rounded()))
        case "boolean": return value == 0 ? "no" : "yes"
        case "ms": return value.formatted(.number.precision(.fractionLength(0...2)).locale(locale)) + " ms"
        default: return value.formatted(.number.precision(.fractionLength(0...2)).locale(locale))
        }
    }

    /// "reported above 2%". Nothing for a yes or no, and nothing where any at all is reported: "3 failed" says enough.
    public static func limit(_ evidence: FindingWhy.Evidence, locale: Locale = .current) -> String? {
        guard let threshold = evidence.threshold, evidence.unit != "boolean" else { return nil }
        let words: String? = switch evidence.comparison {
        case "gt": threshold > 0 ? "above" : nil
        case "gte": "from"
        case "lt": "below"
        case "lte": "at or below"
        default: nil
        }
        return words.map { "reported \($0) \(value(threshold, unit: evidence.unit, locale: locale))" }
    }

    /// "in the last hour"
    public static func window(_ seconds: Int64?) -> String? {
        guard let seconds, seconds > 0 else { return nil }
        if seconds == 3_600 { return "in the last hour" }
        if seconds > 86_400, seconds % 86_400 == 0 { return "in the last \(seconds / 86_400) days" }
        if seconds % 3_600 == 0 { return "in the last \(seconds / 3_600) hours" }
        return "in the last \(duration(seconds))"
    }

    /// "42 s", "25 min", "11 h 48 min", "3 d 4 h".
    public static func duration(_ seconds: Int64) -> String {
        var rest = max(seconds, 0)
        var parts: [String] = []
        for (size, unit) in [(86_400, "d"), (3_600, "h"), (60, "min"), (1, "s")] as [(Int64, String)] {
            if rest >= size || (parts.isEmpty && size == 1) {
                parts.append("\(rest / size) \(unit)")
            } else if !parts.isEmpty {
                // Only neighbours: "3 d", not "3 d 12 min".
                break
            }
            rest %= size
            // Seconds matter while they are all there is.
            if parts.count == 2 || unit == "min" && !parts.isEmpty { break }
        }
        return parts.joined(separator: " ")
    }

    /// A moment of today is a time of day, any other a date with it.
    public static func moment(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current)
        -> String {
        var style = calendar.isDate(date, inSameDayAs: now)
            ? Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
            : Date.FormatStyle(locale: locale).month(.abbreviated).day().hour().minute()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// "Open since 10:31 AM, 6 h"
    public static func open(since date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current)
        -> String {
        let seconds = Int64(max(0, now.timeIntervalSince(date)))
        let long = seconds < 60 ? "less than a minute" : duration(seconds)
        return "Open since \(moment(date, now: now, calendar: calendar, locale: locale)), \(long)"
    }

    /// "opened 3 times in 7 days"; nothing the first time.
    public static func often(_ count: Int64?) -> String? {
        guard let count, count > 1 else { return nil }
        return "opened \(count) times in 7 days"
    }
}
