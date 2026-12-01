public import Foundation
public import VHLockbox

/// How long a new lockbox's link works. The node caps it at its `lockbox.max_expiry_days` and says so when it refuses.
public enum LockboxExpiry: Int, Sendable, Hashable, CaseIterable, Identifiable {
    case oneDay = 1
    case threeDays = 3
    case oneWeek = 7
    case twoWeeks = 14
    case thirtyDays = 30

    public static let standard = LockboxExpiry.oneWeek

    public var id: Int { rawValue }
    public var seconds: Int64 { Int64(rawValue) * 86_400 }

    public var title: String {
        switch self {
        case .oneDay: "1 day"
        case .threeDays: "3 days"
        case .oneWeek: "1 week"
        case .twoWeeks: "2 weeks"
        case .thirtyDays: "30 days"
        }
    }
}

extension LockboxFieldKind {
    /// The kind in the field builder's menu.
    public var title: String {
        switch self {
        case .password: "Password"
        case .username: "Username"
        case .text: "Text"
        case .url: "Web address"
        case .note: "Long text"
        case .secret: "Secret or key"
        }
    }

    /// Shown on several lines: long text, and secrets such as private keys.
    public var isMultiline: Bool { self == .note || self == .secret }
}

extension LockboxPreset {
    /// An SF Symbol for the preset's button.
    public var systemImage: String {
        switch self {
        case .websiteLogin: "globe"
        case .apiKey: "key"
        case .database: "cylinder"
        case .sftpSSH: "terminal"
        case .wifi: "wifi"
        }
    }
}

/// The create sheet's form: what the person types, checked with the node's limits (`LockboxTemplateBuilder` and
/// `LockboxTemplate.validateLimits`) before anything is sent, and turned into the builder the coordinator takes.
/// Text is trimmed of surrounding spaces when it is built; the limits count the trimmed text as the node would.
public struct LockboxDraft: Sendable, Hashable {
    /// One field the client is asked. `id` is the row's identity in the form only; the template's field ids are made
    /// from the labels when the lockbox is built.
    public struct Field: Identifiable, Sendable, Hashable {
        public let id: UUID
        public var label: String
        public var kind: LockboxFieldKind
        public var hint: String
        public var required: Bool

        public init(id: UUID = UUID(), label: String = "", kind: LockboxFieldKind = .text, hint: String = "",
                    required: Bool = false) {
            self.id = id
            self.label = label
            self.kind = kind
            self.hint = hint
            self.required = required
        }

        init(_ field: LockboxTemplateField) {
            self.init(label: field.label, kind: field.kind, hint: field.hint, required: field.required)
        }
    }

    /// What keeps the draft from being sent, first one per place.
    public enum Problem: Sendable, Hashable {
        case title
        case from
        case message
        case noFields
        case tooManyFields
        case label(UUID)
        case hint(UUID)
        case tooLarge

        public var text: String {
            switch self {
            case .title: "Give it a title of up to \(LockboxTemplate.maxTitle) characters."
            case .from: "Keep “From” to \(LockboxTemplate.maxFrom) characters."
            case .message: "Keep the message to \(LockboxTemplate.maxMessage) characters."
            case .noFields: "Ask for at least one thing: add a field or pick a preset."
            case .tooManyFields: "Ask for at most \(LockboxTemplate.maxFields) fields."
            case .label: "Each field needs a label of up to \(LockboxTemplate.maxLabel) characters."
            case .hint: "Keep each hint to \(LockboxTemplate.maxHint) characters."
            case .tooLarge: "The request is too long. Shorten the message or ask for fewer fields."
            }
        }
    }

    public var title: String
    public var from: String
    public var message: String
    public var fields: [Field]
    public var allowExtra: Bool
    public var allowNote: Bool
    public var expiry: LockboxExpiry

    /// An empty draft signed with `from` (the signed-in user's name).
    public init(from: String = "") {
        title = ""
        self.from = from
        message = ""
        fields = []
        allowExtra = false
        allowNote = false
        expiry = .standard
    }

    /// "Send Again": the questions of an earlier lockbox, with a fresh key and link once built.
    public init(template: LockboxTemplate, from fallback: String = "") {
        title = template.title
        let trimmedFrom = template.from.trimmingCharacters(in: .whitespacesAndNewlines)
        from = trimmedFrom.isEmpty ? fallback : template.from
        message = template.message
        fields = template.fields.map(Field.init)
        allowExtra = template.allowExtra
        allowNote = template.allowNote
        expiry = .standard
    }

    // MARK: Editing

    /// Appends a preset's fields; the title takes the preset's when it is still empty.
    public mutating func add(_ preset: LockboxPreset) {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { title = preset.title }
        fields += preset.fields.map(Field.init)
    }

    /// Appends an empty field and returns its id (to focus its label).
    @discardableResult
    public mutating func addField(kind: LockboxFieldKind = .text) -> UUID {
        let field = Field(kind: kind)
        fields.append(field)
        return field.id
    }

    public mutating func remove(_ id: UUID) {
        fields.removeAll { $0.id == id }
    }

    /// Moves the field one place up (`by: -1`) or down (`by: 1`); nothing at either end.
    public mutating func move(_ id: UUID, by offset: Int) {
        guard let index = fields.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard fields.indices.contains(target) else { return }
        fields.swapAt(index, target)
    }

    /// For `onMove` in a list.
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { fields[$0] }
        var rest = fields.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let before = source.filter { $0 < destination }.count
        rest.insert(contentsOf: moving, at: min(max(destination - before, 0), rest.count))
        fields = rest
    }

    public func canMove(_ id: UUID, by offset: Int) -> Bool {
        guard let index = fields.firstIndex(where: { $0.id == id }) else { return false }
        return fields.indices.contains(index + offset)
    }

    // MARK: Checking

    /// Every problem, in form order. Empty means the node takes it.
    public var problems: [Problem] {
        var found: [Problem] = []
        if !(1...LockboxTemplate.maxTitle).contains(Self.length(title)) { found.append(.title) }
        if Self.length(from) > LockboxTemplate.maxFrom { found.append(.from) }
        if Self.length(message) > LockboxTemplate.maxMessage { found.append(.message) }
        if fields.isEmpty { found.append(.noFields) }
        if fields.count > LockboxTemplate.maxFields { found.append(.tooManyFields) }
        for field in fields {
            if !(1...LockboxTemplate.maxLabel).contains(Self.length(field.label)) { found.append(.label(field.id)) }
            if Self.length(field.hint) > LockboxTemplate.maxHint { found.append(.hint(field.id)) }
        }
        if found.isEmpty, (try? builder().build()) == nil { found.append(.tooLarge) }
        return found
    }

    public var isReady: Bool { problems.isEmpty }

    public func problem(for field: UUID) -> Problem? {
        problems.first { $0 == .label(field) || $0 == .hint(field) }
    }

    // MARK: Building

    /// The builder for ``LockboxCoordinator/create(_:expiresInSeconds:)``: trimmed text, field ids from the labels.
    public func builder() -> LockboxTemplateBuilder {
        var builder = LockboxTemplateBuilder(title: Self.trim(title), from: Self.trim(from), message: Self.trim(message),
                                             allowExtra: allowExtra, allowNote: allowNote)
        for field in fields {
            builder.addField(label: Self.trim(field.label), kind: field.kind, hint: Self.trim(field.hint),
                             required: field.required)
        }
        return builder
    }

    public var expiresInSeconds: Int64 { expiry.seconds }

    private static func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The node counts Unicode code points.
    private static func length(_ text: String) -> Int { trim(text).unicodeScalars.count }
}
