public import Foundation

/// What a field asks for (design/core/lockbox.md, "Template").
public enum LockboxFieldKind: String, Codable, Sendable, Hashable, CaseIterable {
    case password, username, text, url, note, secret

    /// Whether the answer is hidden until revealed.
    public var isConcealed: Bool { self == .password || self == .secret }
}

public struct LockboxTemplateField: Codable, Sendable, Hashable {
    public var id: String
    public var label: String
    public var kind: LockboxFieldKind
    public var hint: String
    public var required: Bool

    public init(id: String, label: String, kind: LockboxFieldKind, hint: String = "", required: Bool = false) {
        self.id = id
        self.label = label
        self.kind = kind
        self.hint = hint
        self.required = required
    }

    enum CodingKeys: String, CodingKey { case id, label, kind, hint, required }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        kind = try c.decode(LockboxFieldKind.self, forKey: .kind)
        hint = try c.decodeIfPresent(String.self, forKey: .hint) ?? ""
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
    }
}

/// A lockbox template. The node stores and serves the template as an exact string and the envelope hashes those
/// bytes, so keep the string (``text()`` or ``LockboxTemplateBuilder/build()``), never a re-encoding of this model.
public struct LockboxTemplate: Codable, Sendable, Hashable {
    public static let maxBytes = 16 * 1024
    public static let maxTitle = 120
    public static let maxFrom = 120
    public static let maxMessage = 2000
    public static let maxFields = 32
    public static let maxFieldID = 32
    public static let maxLabel = 80
    public static let maxHint = 200

    public var v: Int = 1
    public var title: String
    public var from: String
    public var message: String
    public var fields: [LockboxTemplateField]
    public var allowExtra: Bool
    public var allowNote: Bool

    public init(title: String, from: String = "", message: String = "", fields: [LockboxTemplateField],
                allowExtra: Bool = false, allowNote: Bool = false) {
        self.title = title
        self.from = from
        self.message = message
        self.fields = fields
        self.allowExtra = allowExtra
        self.allowNote = allowNote
    }

    enum CodingKeys: String, CodingKey {
        case v, title, from, message, fields
        case allowExtra = "allow_extra"
        case allowNote = "allow_note"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        title = try c.decode(String.self, forKey: .title)
        from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        fields = try c.decode([LockboxTemplateField].self, forKey: .fields)
        allowExtra = try c.decodeIfPresent(Bool.self, forKey: .allowExtra) ?? false
        allowNote = try c.decodeIfPresent(Bool.self, forKey: .allowNote) ?? false
    }

    /// The node's refusals (core `lockbox::validateTemplate`), first one found.
    public enum Invalid: Error, Sendable, Equatable {
        case empty
        case tooLarge
        /// Not one JSON object of valid UTF-8, or nested deeper than a template.
        case malformed
        case duplicateKey
        case unknownKey(String)
        case version
        case title
        case from
        case message
        case fieldCount
        /// Field `index` is not an object or lacks id, label or kind.
        case fieldMalformed(Int)
        case fieldID(Int)
        case duplicateFieldID(String)
        case label(Int)
        case kind(Int)
        case hint(Int)
        /// A flag that is not true or false (`allow_extra`, `allow_note`, `fields[i].required`).
        case flag(String)
    }

    // MARK: reading a served template

    /// Parses and validates a template string with the node's rules: `v` = 1, `title` 1–120, `from` ≤ 120,
    /// `message` ≤ 2000, 1–32 fields, ids `^[a-z0-9_]{1,32}$` and unique, `label` 1–80, `hint` ≤ 200, known kinds,
    /// no unknown or repeated keys, at most 16 KiB. Lengths count Unicode code points.
    public static func parse(_ text: String) throws(Invalid) -> LockboxTemplate {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { throw .empty }
        guard bytes.count <= maxBytes else { throw .tooLarge }
        let doc: StrictJSON.Value
        do {
            doc = try StrictJSON.parse(bytes, maxDepth: 3)
        } catch {
            throw error == .duplicateKey ? .duplicateKey : .malformed
        }
        guard case .object(let members) = doc else { throw .malformed }
        let top = Dictionary(members, uniquingKeysWith: { a, _ in a })
        for (key, _) in members where !topKeys.contains(key) { throw .unknownKey(key) }

        guard case .number(let version)? = top["v"], version == "1" else { throw .version }
        guard let title = top["title"]?.text else { throw .title }
        let from = try optionalText(top["from"], .from)
        let message = try optionalText(top["message"], .message)
        let allowExtra = try flag(top["allow_extra"], "allow_extra")
        let allowNote = try flag(top["allow_note"], "allow_note")
        guard case .array(let rawFields)? = top["fields"] else { throw .fieldCount }

        var fields: [LockboxTemplateField] = []
        for (index, raw) in rawFields.enumerated() {
            guard case .object(let fm) = raw else { throw .fieldMalformed(index) }
            for (key, _) in fm where !fieldKeys.contains(key) { throw .unknownKey("fields[\(index)].\(key)") }
            let f = Dictionary(fm, uniquingKeysWith: { a, _ in a })
            guard let id = f["id"]?.text, let label = f["label"]?.text, let kindText = f["kind"]?.text
            else { throw .fieldMalformed(index) }
            guard let kind = LockboxFieldKind(rawValue: kindText) else { throw .kind(index) }
            let hint: String
            switch f["hint"] {
            case nil: hint = ""
            case .some(let value):
                guard let text = value.text else { throw .hint(index) }
                hint = text
            }
            fields.append(LockboxTemplateField(id: id, label: label, kind: kind, hint: hint,
                                               required: try flag(f["required"], "fields[\(index)].required")))
        }
        let template = LockboxTemplate(title: title, from: from, message: message, fields: fields,
                                       allowExtra: allowExtra, allowNote: allowNote)
        try template.validateLimits()
        return template
    }

    // MARK: writing

    /// Validates this template and returns its deterministic text: keys in the spec's order, `from` and `message`
    /// always present, `hint` only when not empty, `required` always, strings escaped as `JSON.stringify` does.
    public func text() throws(Invalid) -> String {
        guard v == 1 else { throw .version }
        try validateLimits()
        let text = encoded()
        guard text.utf8.count <= Self.maxBytes else { throw .tooLarge }
        return text
    }

    /// Checks the limits without producing the text (the size limit needs ``text()``).
    public func validate() throws(Invalid) {
        _ = try text()
    }

    // MARK: internals

    private static let topKeys: Set<String> = ["v", "title", "from", "message", "fields", "allow_extra", "allow_note"]
    private static let fieldKeys: Set<String> = ["id", "label", "kind", "hint", "required"]

    func encoded() -> String {
        let q = StrictJSON.quote
        let fieldText = fields.map { f in
            var s = "{\"id\":\(q(f.id)),\"label\":\(q(f.label)),\"kind\":\(q(f.kind.rawValue))"
            if !f.hint.isEmpty { s += ",\"hint\":\(q(f.hint))" }
            return s + ",\"required\":\(f.required)}"
        }
        return "{\"v\":1,\"title\":\(q(title)),\"from\":\(q(from)),\"message\":\(q(message)),\"fields\":["
            + fieldText.joined(separator: ",") + "],\"allow_extra\":\(allowExtra),\"allow_note\":\(allowNote)}"
    }

    func validateLimits() throws(Invalid) {
        guard (1...Self.maxTitle).contains(title.unicodeScalars.count) else { throw .title }
        guard from.unicodeScalars.count <= Self.maxFrom else { throw .from }
        guard message.unicodeScalars.count <= Self.maxMessage else { throw .message }
        guard (1...Self.maxFields).contains(fields.count) else { throw .fieldCount }
        var ids = Set<String>()
        for (index, f) in fields.enumerated() {
            guard Self.isFieldID(f.id) else { throw .fieldID(index) }
            guard ids.insert(f.id).inserted else { throw .duplicateFieldID(f.id) }
            guard (1...Self.maxLabel).contains(f.label.unicodeScalars.count) else { throw .label(index) }
            guard f.hint.unicodeScalars.count <= Self.maxHint else { throw .hint(index) }
        }
    }

    /// `^[a-z0-9_]{1,32}$`.
    public static func isFieldID(_ id: String) -> Bool {
        let utf8 = Array(id.utf8)
        return (1...maxFieldID).contains(utf8.count)
            && utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F }
    }

    private static func optionalText(_ value: StrictJSON.Value?, _ problem: Invalid) throws(Invalid) -> String {
        guard let value else { return "" }
        guard let text = value.text else { throw problem }
        return text
    }

    private static func flag(_ value: StrictJSON.Value?, _ name: String) throws(Invalid) -> Bool {
        switch value {
        case nil: return false
        case .bool(let b)?: return b
        default: throw .flag(name)
        }
    }
}

/// A template ready for `lockbox.create`: the exact string to send and keep, its model and its SHA-256.
public struct BuiltLockboxTemplate: Sendable, Hashable {
    public let template: LockboxTemplate
    public let text: String
    public var sha256: Data { LBX1.templateSHA256(text) }
}

/// Assembles a template from presets and custom fields, generating field ids, and produces its exact text.
public struct LockboxTemplateBuilder: Sendable, Hashable {
    public var title: String
    public var from: String
    public var message: String
    public var fields: [LockboxTemplateField]
    public var allowExtra: Bool
    public var allowNote: Bool

    public init(title: String = "", from: String = "", message: String = "", fields: [LockboxTemplateField] = [],
                allowExtra: Bool = false, allowNote: Bool = false) {
        self.title = title
        self.from = from
        self.message = message
        self.fields = fields
        self.allowExtra = allowExtra
        self.allowNote = allowNote
    }

    /// Starts from a preset: its fields and its suggested title.
    public init(preset: LockboxPreset, from: String = "", message: String = "") {
        self.init(title: preset.title, from: from, message: message)
        add(preset)
    }

    /// Appends a preset's fields; an id already in use gets a numeric suffix.
    public mutating func add(_ preset: LockboxPreset) {
        for field in preset.fields {
            var f = field
            f.id = uniqueID(from: field.id)
            fields.append(f)
        }
    }

    /// Appends a field with an id made from its label; returns the id.
    @discardableResult
    public mutating func addField(label: String, kind: LockboxFieldKind, hint: String = "", required: Bool = false) -> String {
        let id = uniqueID(from: Self.slug(label))
        fields.append(LockboxTemplateField(id: id, label: label, kind: kind, hint: hint, required: required))
        return id
    }

    public func build() throws(LockboxTemplate.Invalid) -> BuiltLockboxTemplate {
        let template = LockboxTemplate(title: title, from: from, message: message, fields: fields,
                                       allowExtra: allowExtra, allowNote: allowNote)
        return BuiltLockboxTemplate(template: template, text: try template.text())
    }

    /// `[a-z0-9_]`, runs of anything else as one `_`, at most 32 characters; `field` when nothing is left.
    static func slug(_ label: String) -> String {
        var out = ""
        for scalar in label.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, !out.hasSuffix("_") {
                out += "_"
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        out = String(out.prefix(LockboxTemplate.maxFieldID))
        return out.isEmpty ? "field" : out
    }

    private func uniqueID(from base: String) -> String {
        let used = Set(fields.map(\.id))
        guard used.contains(base) else { return base }
        var n = 2
        while true {
            let suffix = "_\(n)"
            let candidate = String(base.prefix(LockboxTemplate.maxFieldID - suffix.count)) + suffix
            if !used.contains(candidate) { return candidate }
            n += 1
        }
    }
}

/// Ready-made field sets, as data.
public enum LockboxPreset: String, Sendable, Hashable, CaseIterable, Codable {
    case websiteLogin
    case apiKey
    case database
    case sftpSSH
    case wifi

    public var title: String {
        switch self {
        case .websiteLogin: "Website login"
        case .apiKey: "API key"
        case .database: "Database access"
        case .sftpSSH: "SFTP / SSH access"
        case .wifi: "Wi-Fi network"
        }
    }

    public var fields: [LockboxTemplateField] {
        switch self {
        case .websiteLogin:
            [LockboxTemplateField(id: "url", label: "Sign-in page", kind: .url),
             LockboxTemplateField(id: "username", label: "Username or email", kind: .username, required: true),
             LockboxTemplateField(id: "password", label: "Password", kind: .password, required: true)]
        case .apiKey:
            [LockboxTemplateField(id: "service", label: "Service or endpoint", kind: .url),
             LockboxTemplateField(id: "key_id", label: "Key ID", kind: .text, hint: "If the key has a separate ID"),
             LockboxTemplateField(id: "key", label: "API key", kind: .secret, required: true)]
        case .database:
            [LockboxTemplateField(id: "host", label: "Host", kind: .text, required: true),
             LockboxTemplateField(id: "port", label: "Port", kind: .text),
             LockboxTemplateField(id: "database", label: "Database name", kind: .text),
             LockboxTemplateField(id: "username", label: "Username", kind: .username, required: true),
             LockboxTemplateField(id: "password", label: "Password", kind: .password, required: true)]
        case .sftpSSH:
            [LockboxTemplateField(id: "host", label: "Host", kind: .text, required: true),
             LockboxTemplateField(id: "port", label: "Port", kind: .text, hint: "Usually 22"),
             LockboxTemplateField(id: "username", label: "Username", kind: .username, required: true),
             LockboxTemplateField(id: "password", label: "Password", kind: .password, hint: "Leave empty if you use a key"),
             LockboxTemplateField(id: "private_key", label: "Private key", kind: .secret, hint: "Only if you use a key")]
        case .wifi:
            [LockboxTemplateField(id: "ssid", label: "Network name", kind: .text, required: true),
             LockboxTemplateField(id: "password", label: "Password", kind: .password, required: true),
             LockboxTemplateField(id: "security", label: "Security", kind: .text, hint: "For example WPA2 or WPA3")]
        }
    }
}
