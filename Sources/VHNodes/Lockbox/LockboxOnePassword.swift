public import Foundation
import VHCore
import VHLockbox
public import VHOnePassword

/// An opened lockbox as a regular 1Password item ("Save to 1Password…"): which category it becomes and where each
/// value goes, for the sheet's preview, and the item itself once a vault is chosen. Nothing Vaulthalla-specific is
/// added: no tag, no section, no identifier.
///
/// - **Login** when there is at least one username and one password answer: the first username and the first password
///   fill 1Password's built-in fields, and every web address answer becomes one of the item's websites.
/// - **API Credential** when there is a secret answer and no password answer: the first secret is the credential (and
///   the first username, if any, the built-in username).
/// - **Secure Note** otherwise, with every value as a concealed field.
///
/// Every other answer and every row the client added becomes a labelled field: concealed for password and secret
/// answers and for the client's own rows (their content is unknown), text otherwise (a web address answer that isn't
/// a website stays a web address). The client's note becomes the item's notes. Empty answers are left out.
///
/// Values stay in the payload's `SecretBytes`; the draft only refers to them, and the preview never holds them.
public struct LockboxOnePasswordDraft: Sendable {
    /// Where one value goes in the item.
    public enum Destination: Sendable, Hashable {
        case username, password, credential
        case website
        /// A labelled field; `concealed` says whether 1Password hides it.
        case field(concealed: Bool)
        case notes

        public var title: String {
            switch self {
            case .username: "Username"
            case .password: "Password"
            case .credential: "Credential"
            case .website: "Website"
            case .field(let concealed): concealed ? "Hidden field" : "Field"
            case .notes: "Notes"
            }
        }
    }

    /// One row of the preview: the lockbox's label and where its value goes. Never the value.
    public struct Entry: Identifiable, Sendable, Hashable {
        public let id: String
        public let label: String
        public let destination: Destination
    }

    private struct Placed: Sendable {
        let entry: Entry
        let value: SecretBytes
        let kind: OnePasswordNewItem.Field.Kind
    }

    public let category: OnePasswordItemCategory
    /// The item's title unless the user changes it: the lockbox's.
    public let defaultTitle: String
    private let placed: [Placed]

    /// What the preview lists, in item order: built-in fields, websites, the other fields, then the notes.
    public var entries: [Entry] { placed.map(\.entry) }

    public var isEmpty: Bool { placed.isEmpty }

    public init(_ opened: OpenedLockbox) {
        let payload = opened.payload
        let answers = payload.answers.enumerated().filter { $0.element.value.count > 0 }
        let has = { (kind: LockboxFieldKind) in answers.contains { $0.element.kind == kind } }
        let category: OnePasswordItemCategory =
            if has(.username) && has(.password) { .login } else if has(.secret) && !has(.password) { .apiCredential } else { .secureNote }

        var builtIn: [Placed] = []
        var websites: [Placed] = []
        var fields: [Placed] = []
        var claimed: Set<Destination> = []

        func claim(_ destination: Destination) -> Bool {
            claimed.insert(destination).inserted
        }

        for (index, answer) in answers {
            let label = Self.label(answer.label, fallback: "Field \(index + 1)")
            let id = "field.\(answer.id)"
            switch (category, answer.kind) {
            case (.login, .username) where claim(.username), (.apiCredential, .username) where claim(.username):
                builtIn.append(Placed(entry: Entry(id: id, label: label, destination: .username), value: answer.value, kind: .text))
            case (.login, .password) where claim(.password):
                builtIn.append(Placed(entry: Entry(id: id, label: label, destination: .password), value: answer.value, kind: .concealed))
            case (.apiCredential, .secret) where claim(.credential):
                builtIn.append(Placed(entry: Entry(id: id, label: label, destination: .credential), value: answer.value, kind: .concealed))
            case (.login, .url) where Self.isOneLine(answer.value):
                websites.append(Placed(entry: Entry(id: id, label: label, destination: .website), value: answer.value, kind: .url))
            case (.secureNote, _):
                fields.append(Placed(entry: Entry(id: id, label: label, destination: .field(concealed: true)), value: answer.value, kind: .concealed))
            default:
                let kind: OnePasswordNewItem.Field.Kind = answer.kind.isConcealed ? .concealed : answer.kind == .url ? .url : .text
                fields.append(Placed(entry: Entry(id: id, label: label, destination: .field(concealed: kind == .concealed)),
                                     value: answer.value, kind: kind))
            }
        }
        for (index, extra) in payload.extras.enumerated() where extra.value.count > 0 {
            let label = Self.label(extra.label, fallback: "Added field \(index + 1)")
            fields.append(Placed(entry: Entry(id: "extra.\(index)", label: label, destination: .field(concealed: true)),
                                 value: extra.value, kind: .concealed))
        }
        var notes: [Placed] = []
        if let note = payload.note, note.count > 0 {
            notes.append(Placed(entry: Entry(id: "note", label: "Note", destination: .notes), value: note, kind: .text))
        }

        self.category = category
        placed = builtIn + websites + fields + notes
        let titles = [opened.template.title, opened.lockbox.title].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        defaultTitle = Self.label(titles.first { !$0.isEmpty } ?? "", fallback: LockboxCopy.untitled)
    }

    /// The item for `item.create` in `vaultID`, titled `title` (the default title when blank).
    public func item(vaultID: String, title: String) -> OnePasswordNewItem {
        var item = OnePasswordNewItem(vaultID: vaultID, title: Self.label(title, fallback: defaultTitle), category: category)
        for p in placed {
            switch p.entry.destination {
            case .username:
                item.fields.append(.init(label: p.entry.label, kind: .text, purpose: .username, value: p.value))
            case .password:
                item.fields.append(.init(label: p.entry.label, kind: .concealed, purpose: .password, value: p.value))
            case .credential:
                item.fields.append(.init(label: p.entry.label, kind: .concealed, purpose: .credential, value: p.value))
            case .website:
                item.websites.append(.init(url: p.value, label: p.entry.label))
            case .field:
                item.fields.append(.init(label: p.entry.label, kind: p.kind, value: p.value))
            case .notes:
                item.notes = p.value
            }
        }
        return item
    }

    /// A label 1Password's helper takes: one line, no control characters, at most 200 characters.
    static func label(_ raw: String, fallback: String) -> String {
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = cleaned.isEmpty ? fallback : cleaned
        return text.count > 200 ? String(text.prefix(200)) : text
    }

    /// A website address must be one line; a web address answer with a line break stays a field.
    static func isOneLine(_ value: SecretBytes) -> Bool {
        value.withUnsafeBytes { bytes in !bytes.contains { $0 < 0x20 || $0 == 0x7F } }
    }
}

/// The 1Password vault "Save to 1Password…" offers first: the one last saved to with this account, else the account's
/// personal vault, else the first. Remembered in UserDefaults per account (a vault id, nothing else).
public enum LockboxOnePasswordVaultChoice {
    public static func key(account: String) -> String {
        "lockboxes.onePasswordVault." + account.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func remembered(account: String, in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key(account: account))
    }

    public static func remember(_ vaultID: String, account: String, in defaults: UserDefaults = .standard) {
        defaults.set(vaultID, forKey: key(account: account))
    }

    public static func initial(_ vaults: [OnePasswordVaultSummary], remembered: String?) -> String? {
        if let remembered, vaults.contains(where: { $0.id == remembered }) { return remembered }
        let personal = vaults.first { ["personal", "private"].contains($0.title.lowercased()) }
        return (personal ?? vaults.first)?.id
    }
}
