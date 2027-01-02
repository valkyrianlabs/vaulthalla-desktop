import Foundation

/// The per-node areas of the sidebar, in sidebar order (design/architecture.md §3).
public enum NodeSection: String, CaseIterable, Identifiable, Codable, Sendable {
    case overview
    case files
    case vaults
    case mirroredVaults
    case shares
    case lockboxes
    case sync
    case syncConflicts
    case access
    case cost
    case audit
    case credentials
    case s3Gateway
    case email
    case recoveryKeys
    case devices

    public var id: Self { self }

    /// What the sidebar puts under one heading. The first group has none: it is what the server holds.
    public enum Group: CaseIterable, Sendable { case holdings, sharing, oversight, manage }

    public var group: Group {
        switch self {
        case .overview, .files, .vaults, .mirroredVaults: .holdings
        case .shares, .lockboxes, .sync, .syncConflicts: .sharing
        case .access, .cost, .audit: .oversight
        case .credentials, .s3Gateway, .email, .recoveryKeys, .devices: .manage
        }
    }
}

/// A page of the window, as the app remembers it for its next launch. Its keys and section names are persisted.
public struct RestorableSelection: Codable, Hashable, RawRepresentable {
    public var allNodes = true
    public var node: String?
    public var section: NodeSection = .overview
    /// Which page of no one server showed, by the app's own name for it. nil: Home, or a server's page.
    public var page: String?
    /// Which part of the page: a pane of Vaulthalla Cloud, a page of the Overview, a vault.
    public var part: String?

    public init(allNodes: Bool = true, node: String? = nil, section: NodeSection = .overview, page: String? = nil, part: String? = nil) {
        self.allNodes = allNodes
        self.node = node
        self.section = section
        self.page = page
        self.part = part
    }

    public enum NodePage: Equatable {
        case allNodes
        case unavailable(NodeSection)
        case section(NodeSection)
    }

    /// The detail and sidebar share this decision. Nil means the node disappeared.
    public func nodePage(availableSections: [NodeSection]?) -> NodePage {
        guard !allNodes, let availableSections else { return .allNodes }
        return availableSections.contains(section) ? .section(section) : .unavailable(section)
    }

    public init?(rawValue: String) {
        guard let value = try? JSONDecoder().decode(Self.self, from: Data(rawValue.utf8)) else { return nil }
        self = value
    }

    public var rawValue: String {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // RawRepresentable's defaults compare the JSON strings, whose key order can vary.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.allNodes == rhs.allNodes && lhs.node == rhs.node && lhs.section == rhs.section && lhs.page == rhs.page && lhs.part == rhs.part
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(allNodes)
        hasher.combine(node)
        hasher.combine(section)
        hasher.combine(page)
        hasher.combine(part)
    }

    // Spelled out: RawRepresentable would otherwise route Codable through `rawValue` and recurse.
    private enum CodingKeys: String, CodingKey { case allNodes, node, section, page, part }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        allNodes = try container.decodeIfPresent(Bool.self, forKey: .allNodes) ?? true
        node = try container.decodeIfPresent(String.self, forKey: .node)
        let named = try? container.decodeIfPresent(String.self, forKey: .section)
        section = named.flatMap(NodeSection.init) ?? .overview
        // A page this version doesn't have: Home.
        if named != nil, NodeSection(rawValue: named!) == nil { allNodes = true }
        page = try? container.decodeIfPresent(String.self, forKey: .page)
        part = try? container.decodeIfPresent(String.self, forKey: .part)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(allNodes, forKey: .allNodes)
        try container.encodeIfPresent(node, forKey: .node)
        try container.encode(section, forKey: .section)
        try container.encodeIfPresent(page, forKey: .page)
        try container.encodeIfPresent(part, forKey: .part)
    }
}

/// Which page opening a node lands on: the page this run of the app last showed for that node, else its Overview. A
/// caller that names a section (a section row, a menu item, a notification about a section) gets that section.
///
/// It lives in memory only: a new run starts with none, and the window's own restored selection (the node and section
/// it was last on) is a named section like any other. A remembered section the node no longer offers resolves the way
/// any selected section does (``RestorableSelection/nodePage(availableSections:)``).
public struct NodeSectionMemory: Equatable, Sendable {
    private var sections: [String: NodeSection] = [:]

    public init() {}

    /// The section opening `node` shows: `section` when the caller names one, else the one remembered for it.
    public func landing(on node: String, section: NodeSection? = nil) -> NodeSection {
        section ?? sections[node] ?? .overview
    }

    /// The window now shows `selection`: when that is a node's page, it is what opening that node returns to.
    public mutating func record(_ selection: RestorableSelection) {
        guard !selection.allNodes, let node = selection.node else { return }
        sections[node] = selection.section
    }

    /// A node this Mac no longer has.
    public mutating func forget(_ node: String) {
        sections[node] = nil
    }

    /// Keeps only the nodes still listed (after the registry was read again).
    public mutating func keep(only nodes: Set<String>) {
        sections = sections.filter { nodes.contains($0.key) }
    }
}

/// The vault chooser opens a remembered or sole vault only on an automatic entry to Files.
public enum VaultBrowserStart: Equatable, Sendable {
    case automatic
    case chooser

    public func suggestedVault(remembered: Int64?, openable: [Int64]) -> Int64? {
        guard self == .automatic else { return nil }
        if let remembered, openable.contains(remembered) { return remembered }
        return openable.count == 1 ? openable.first : nil
    }
}

/// The Files toolbar also names a vault opened by ID before the node returns its name.
public func filesVaultTitle(vaultID: Int64?, name: String?) -> String {
    guard let vaultID else { return "Choose a Vault" }
    return name ?? "Vault #\(vaultID)"
}
