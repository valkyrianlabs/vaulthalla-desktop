import Foundation

/// The per-node areas of the sidebar, in sidebar order (design/architecture.md §3).
public enum NodeSection: String, CaseIterable, Identifiable, Codable, Sendable {
    case overview
    case files
    case vaults
    case mirroredVaults
    case credentials
    case shares
    case lockboxes
    case access
    case syncConflicts
    case cost
    case s3Gateway
    case recoveryKeys
    case devices

    public var id: Self { self }
}

/// The last window selection in scene storage. Its keys and section names are persisted.
public struct RestorableSelection: Codable, Hashable, RawRepresentable {
    public var allNodes = true
    public var node: String?
    public var section: NodeSection = .overview

    public init(allNodes: Bool = true, node: String? = nil, section: NodeSection = .overview) {
        self.allNodes = allNodes
        self.node = node
        self.section = section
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
        lhs.allNodes == rhs.allNodes && lhs.node == rhs.node && lhs.section == rhs.section
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(allNodes)
        hasher.combine(node)
        hasher.combine(section)
    }

    // Spelled out: RawRepresentable would otherwise route Codable through `rawValue` and recurse.
    private enum CodingKeys: String, CodingKey { case allNodes, node, section }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        allNodes = try container.decodeIfPresent(Bool.self, forKey: .allNodes) ?? true
        node = try container.decodeIfPresent(String.self, forKey: .node)
        section = (try? container.decodeIfPresent(NodeSection.self, forKey: .section)) ?? .overview
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(allNodes, forKey: .allNodes)
        try container.encodeIfPresent(node, forKey: .node)
        try container.encode(section, forKey: .section)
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
