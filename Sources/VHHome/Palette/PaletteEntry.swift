public import VHCore

/// One thing the command palette can reach.
public struct PaletteEntry: Sendable, Hashable, Identifiable {
    /// What it is. Each kind stands together under its heading.
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case finding, server, page, vault, trend, person, group, share, action, setting
    }

    public enum Heading: Sendable, Hashable {
        /// Before anything is typed.
        case attention, recent
        case kind(Kind)

        /// The web console's words, where it has the same.
        public var title: String {
            switch self {
            case .attention: "Needs attention"
            case .recent: "Where you were"
            case .kind(.finding): "Findings"
            case .kind(.server): "Servers"
            case .kind(.page): "Go to"
            case .kind(.vault): "Vaults"
            case .kind(.trend): "Trends"
            case .kind(.person): "Users"
            case .kind(.group): "Groups"
            case .kind(.share): "Share links"
            case .kind(.action): "Do something"
            case .kind(.setting): "Settings"
            }
        }
    }

    /// What ⌘Return does instead, in words short enough for a key's label.
    public struct Second: Sendable, Hashable {
        public var label: String
        public var target: PaletteTarget

        public init(_ label: String, _ target: PaletteTarget) { (self.label, self.target) = (label, target) }
    }

    /// Made of opaque ids only, so that what was chosen can be remembered without a name.
    public var id: String
    public var kind: Kind
    public var title: String
    /// Said beside it: where it is, what it is, or how it stands.
    public var detail: String?
    /// The server it belongs to, or This Mac; nil for what belongs to the app.
    public var place: String?
    public var node: NodeID?
    /// More words it is found by.
    public var words: String
    /// Lifts it over others that match as well.
    public var weight: Double
    public var target: PaletteTarget
    public var second: Second?
    /// How bad it is, of a finding.
    public var tone: HomeDashboard.Tone?
    /// It asks for a person now: nobody acknowledged or silenced it.
    public var needsAttention: Bool
    /// Its menu item's keys, as the menu shows them.
    public var keys: String?

    public init(_ id: String, _ kind: Kind, _ title: String, detail: String? = nil, place: String? = nil, node: NodeID? = nil,
                words: String = "", weight: Double = 0, target: PaletteTarget, second: Second? = nil,
                tone: HomeDashboard.Tone? = nil, needsAttention: Bool = false, keys: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.place = place
        self.node = node
        self.words = words
        self.weight = weight
        self.target = target
        self.second = second
        self.tone = tone
        self.needsAttention = needsAttention
        self.keys = keys
    }

    /// Somewhere to be, as opposed to something to do.
    public var isPlace: Bool { kind != .action && kind != .setting && kind != .finding }
}

/// What choosing an entry does. Every one of them is a place or a button the app has anyway.
public enum PaletteTarget: Sendable, Hashable {
    case home, allNodes, allRecoveryKeys, thisMac
    /// A pane of Vaulthalla Cloud, by its name in the app.
    case cloud(String)
    case server(NodeID)
    case page(NodeID, NodeSection)
    /// A Health page behind the Overview, by its name in the app.
    case health(NodeID, String)
    case access(NodeID, PaletteAccess)
    case vault(NodeID, Int64)
    case files(NodeID, Int64)
    case vaultTrends(NodeID, Int64)
    /// A server's trend, by the series it leads with.
    case trend(NodeID, String)
    /// ``HealthFindings/key(_:_:)``
    case finding(NodeID, String)
    /// The place a finding's remedy names.
    case remedy(NodeID, String)
    case attention(HomeDashboard.Attention.Target)
    case person(NodeID, Int64)
    case group(NodeID, Int64)
    case share(NodeID, String)
    case browseLocal(String)
    case settings(PaletteSettings)
    case run(PaletteAction)
}

public enum PaletteAccess: String, Sendable, Hashable, CaseIterable { case users, groups, roles }

/// Settings' panes, as the app names them.
public enum PaletteSettings: String, Sendable, Hashable, CaseIterable {
    case general, security, notifications, agents, onePassword, finder, about
}

/// The app's own buttons and menu items.
public enum PaletteAction: Sendable, Hashable {
    case addNode, linkServers, openSettings, lock, checkForUpdates, refresh, toggleSidebar, reportProblem, unlockSensitive
    case newLocalVault, recoverLocalVault, localRoles
    case pair(NodeID), retryConnection(NodeID), setupGuide(NodeID)
    case newVault(NodeID), newShare(NodeID), newLockbox(NodeID), newUser(NodeID), newGroup(NodeID), newAdminRole(NodeID), newVaultRole(NodeID)
    case addCredential(NodeID), pairDevice(NodeID), acceptLink(NodeID), backUpKeys(NodeID)
    /// One bucket of a vault with several.
    case syncBucket(NodeID, vault: Int64, bucket: Int64)
}
