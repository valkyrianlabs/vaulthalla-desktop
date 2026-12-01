public import VHCore

// Plain 1Password items (`vaults.list`, `item.create`): for saving something the user received, such as an opened
// lockbox, as a regular entry. Nothing Vaulthalla-specific goes into these items.

/// One vault the 1Password account shows (`vaults.list`). 1Password doesn't say whether the user may write to it;
/// creating an item in a read-only vault fails with `denied`.
public struct OnePasswordVaultSummary: Sendable, Equatable, Hashable, Identifiable, Decodable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    enum CodingKeys: String, CodingKey {
        case id = "vault_id"
        case title
    }
}

/// The item's category, as 1Password names it in its app.
public enum OnePasswordItemCategory: String, Sendable, Hashable, CaseIterable {
    case login
    case apiCredential = "api_credential"
    case secureNote = "secure_note"

    public var title: String {
        switch self {
        case .login: "Login"
        case .apiCredential: "API Credential"
        case .secureNote: "Secure Note"
        }
    }
}

/// A new item for `item.create`. Values are `SecretBytes` (UTF-8 text), base64-encoded straight into the request
/// buffer; the description never shows them.
public struct OnePasswordNewItem: Sendable, CustomStringConvertible {
    public struct Field: Sendable, CustomStringConvertible {
        public enum Kind: String, Sendable, Hashable {
            case text, concealed, url
        }

        /// The category's built-in slot: `username`/`password` on a login, `username`/`credential` on an API
        /// credential. A built-in field has no section.
        public enum Purpose: String, Sendable, Hashable {
            case username, password, credential
        }

        public var label: String
        public var kind: Kind
        public var section: String?
        public var purpose: Purpose?
        public var value: SecretBytes

        public init(label: String, kind: Kind, section: String? = nil, purpose: Purpose? = nil, value: SecretBytes) {
            self.label = label
            self.kind = kind
            self.section = section
            self.purpose = purpose
            self.value = value
        }

        public var description: String {
            "Field(\(label), \(kind.rawValue)\(purpose.map { ", \($0.rawValue)" } ?? ""), redacted)"
        }
    }

    /// An autofill address (logins only).
    public struct Website: Sendable, CustomStringConvertible {
        public var url: SecretBytes
        public var label: String?

        public init(url: SecretBytes, label: String? = nil) {
            self.url = url
            self.label = label
        }

        public var description: String { "Website(redacted)" }
    }

    public var vaultID: String
    public var title: String
    public var category: OnePasswordItemCategory
    public var fields: [Field]
    public var websites: [Website]
    public var notes: SecretBytes?

    public init(
        vaultID: String, title: String, category: OnePasswordItemCategory, fields: [Field] = [],
        websites: [Website] = [], notes: SecretBytes? = nil
    ) {
        self.vaultID = vaultID
        self.title = title
        self.category = category
        self.fields = fields
        self.websites = websites
        self.notes = notes
    }

    public var description: String {
        "OnePasswordNewItem(\(category.rawValue), \(fields.count) fields, \(websites.count) websites, "
            + "notes: \(notes == nil ? "none" : "redacted"))"
    }

    /// A generous upper bound on the request line's size.
    var requestCapacity: Int {
        func b64(_ n: Int) -> Int { (n + 2) / 3 * 4 }
        return 512 + title.utf8.count * 6 + b64(notes?.count ?? 0)
            + fields.reduce(0) { $0 + 96 + $1.label.utf8.count * 6 + ($1.section?.utf8.count ?? 0) * 6 + b64($1.value.count) }
            + websites.reduce(0) { $0 + 48 + ($1.label?.utf8.count ?? 0) * 6 + b64($1.url.count) }
    }
}

/// What `item.create` made.
public struct OnePasswordCreatedItem: Sendable, Equatable, Decodable {
    public let itemID: String
    public let vaultID: String
    public let title: String
    public let category: String

    public init(itemID: String, vaultID: String, title: String, category: String) {
        self.itemID = itemID
        self.vaultID = vaultID
        self.title = title
        self.category = category
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case vaultID = "vault_id"
        case title, category
    }
}

struct WireVaults: Decodable {
    let vaults: [OnePasswordVaultSummary]
}

/// Writing plain items to 1Password: the bundled helper (`OnePasswordHelper`), or a stand-in (previews, tests).
public protocol OnePasswordItemWriter: Sendable {
    /// Connects to the account (1Password may ask for Touch ID). Required before the others.
    func checkAccount(_ account: String) async throws -> OnePasswordAccountStatus
    /// Every vault the account shows, sorted by title.
    func listVaults() async throws -> [OnePasswordVaultSummary]
    /// Creates a regular item and returns its id.
    func createItem(_ item: OnePasswordNewItem) async throws -> OnePasswordCreatedItem
}

extension OnePasswordHelper: OnePasswordItemWriter {}
