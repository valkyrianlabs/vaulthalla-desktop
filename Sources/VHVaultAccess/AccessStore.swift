public import Foundation
public import VHVaultKeys

/// Where AI apps' grants are kept: one generic-password item in the app's own keychain group (the app-only group of
/// ``AccountKeychain``, which the File Provider extension and `vaulthalla-mcp.app` are not entitled to), never a file or
/// UserDefaults, which an AI app with a shell could edit to widen its own role. A build without that entitlement (a
/// development build) uses the file keychain, as ``KeychainAccountItemStore/standard()`` does.
///
/// The item holds one versioned document:
///
/// ```json
/// {"format": "vh.ai-access", "version": 1, "roles": [...], "grants": [...]}
/// ```
///
/// A newer version, a damaged item or one that can't be read denies everything, is said in words, and is never written
/// over: changes wait until the item reads again (or, for a damaged one only, until the owner chooses to start over).
public struct AccessStore: Sendable {
    public static let service = "sh.vaulthalla.app.ai-access"
    public static let item = "grants"
    public static let format = "vh.ai-access"
    public static let currentVersion = 1

    public let items: any AccountItemStore

    public init(items: any AccountItemStore) {
        self.items = items
    }

    /// The app's store: the app-only group when this process is signed with one, the file keychain otherwise.
    public static func standard() -> AccessStore {
        if let group = AccountKeychain.accessGroup() {
            AccessStore(items: KeychainAccountItemStore(service: service, keychain: .dataProtection(accessGroup: group)))
        } else {
            AccessStore(items: KeychainAccountItemStore(service: service, keychain: .fileBased))
        }
    }

    /// What the item says.
    public enum State: Hashable, Sendable {
        /// No item: no app has access to anything.
        case empty
        case loaded(AccessBook)
        /// Written by a newer Vaulthalla: refused, never written over.
        case newer(version: Int)
        /// Not the format, or ambiguous: refused, never written over silently.
        case damaged(String)
        /// The keychain didn't answer (locked, or an error): refused until it does.
        case unreadable(String)

        /// The book decisions and edits go by; nil when every request is refused.
        public var book: AccessBook? {
            switch self {
            case .empty: AccessBook()
            case .loaded(let book): book
            case .newer, .damaged, .unreadable: nil
            }
        }

        /// Why nothing is allowed, in words; nil when the store reads.
        public var problem: String? {
            switch self {
            case .empty, .loaded: nil
            case .newer(let version):
                "AI app access was saved by a newer version of Vaulthalla (format \(version)), so this version refuses every request from an AI app and changes nothing. Update Vaulthalla to see and change it."
            case .damaged(let why):
                "AI app access saved on this Mac can't be read (\(why)), so every request from an AI app is refused. Nothing was changed."
            case .unreadable(let why):
                "AI app access couldn't be read from the keychain (\(why)), so every request from an AI app is refused until it can."
            }
        }
    }

    struct Document: Codable {
        var format: String
        var version: Int
        var roles: [CustomRole]
        var grants: [AccessGrant]
    }

    /// Just the version, read before the rest so a newer document is recognized whatever else it holds.
    private struct Header: Decodable {
        var format: String?
        var version: Int?
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    /// The item's bytes as read, and what they say.
    public func load() -> (state: State, bytes: Data?) {
        let data: Data?
        do {
            data = try items.read(Self.item)
        } catch {
            return (.unreadable(Self.words(error)), nil)
        }
        guard let data else { return (.empty, nil) }
        return (Self.parse(data), data)
    }

    static func parse(_ data: Data) -> State {
        guard let header = try? decoder.decode(Header.self, from: data) else { return .damaged("it isn't the expected format") }
        guard header.format == format else { return .damaged("it isn't the expected format") }
        guard let version = header.version, version >= 1 else { return .damaged("it has no valid version") }
        if version > currentVersion { return .newer(version: version) }
        let document: Document
        do {
            document = try decoder.decode(Document.self, from: data)
        } catch {
            return .damaged("part of it is missing or malformed")
        }
        let book = AccessBook(roles: document.roles, grants: document.grants)
        if let problem = book.problem() { return .damaged(problem) }
        return .loaded(book)
    }

    static func encode(_ book: AccessBook) throws -> Data {
        try encoder.encode(Document(format: format, version: currentVersion, roles: book.roles, grants: book.grants))
    }

    /// Writes `book` only if the item still holds `expected` (what was read before the change): a change made meanwhile
    /// elsewhere, a newer version or damage is never written over.
    func save(_ book: AccessBook, expecting expected: Data?) throws(AccessError) {
        let current: Data?
        do {
            current = try items.read(Self.item)
        } catch {
            throw .storeUnavailable(Self.words(error))
        }
        guard current == expected else { throw .changedElsewhere }
        if let current {
            let state = Self.parse(current)
            guard state.book != nil else { throw .storeRefused(state.problem ?? "") }
        }
        do {
            try items.write(Self.item, try Self.encode(book))
        } catch let error as AccountItemError {
            throw .storeUnavailable(Self.words(error))
        } catch {
            throw .storeUnavailable("it couldn't be written")
        }
    }

    /// Removes a damaged item, only when it still holds `expected`. Never a newer version's: that one waits for an update.
    func discardDamaged(expecting expected: Data?) throws(AccessError) {
        let current: Data?
        do {
            current = try items.read(Self.item)
        } catch {
            throw .storeUnavailable(Self.words(error))
        }
        guard let current, current == expected else { throw .changedElsewhere }
        guard case .damaged = Self.parse(current) else { throw .changedElsewhere }
        do {
            try items.delete(Self.item)
        } catch {
            throw .storeUnavailable(Self.words(error))
        }
    }

    static func words(_ error: any Error) -> String {
        switch error as? AccountItemError {
        case .keychain(let status): "keychain error \(status)"
        case .corrupt(let what): what
        case nil: "\(error)"
        }
    }
}

/// Why a change to AI apps' access wasn't made, in words.
public enum AccessError: Error, Hashable, Sendable, CustomStringConvertible {
    case storeRefused(String)
    case storeUnavailable(String)
    case changedElsewhere
    case noSuchRole
    case roleInUse(count: Int)
    case nameNeeded
    case nameTaken(String)
    case notOffered(String)
    case invalidGlob(String)
    case library(String)

    public var description: String {
        switch self {
        case .storeRefused(let why): why
        case .storeUnavailable(let why): "AI app access couldn't be saved (\(why)). Nothing was changed."
        case .changedElsewhere: "AI app access changed while you were editing it. It was read again: try once more."
        case .noSuchRole: "That role no longer exists."
        case .roleInUse(let count): "This role is used by \(count == 1 ? "1 grant" : "\(count) grants"). Choose where they go first."
        case .nameNeeded: "A role needs a name."
        case .nameTaken(let name): "A role named \u{201C}\(name)\u{201D} already exists."
        case .notOffered(let permission): "\(permission) can't be given to an AI app on this Mac."
        case .invalidGlob(let why): "That folder pattern doesn't work: \(why)."
        case .library(let why): "The permission rules refused this: \(why)."
        }
    }
}
