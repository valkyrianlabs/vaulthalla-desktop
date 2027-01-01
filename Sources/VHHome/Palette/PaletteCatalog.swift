public import VHCore
public import VHNodes

/// What the app holds that the palette may name, taken as values when it opens and whenever it changes.
public struct PaletteSource: Sendable, Equatable {
    /// The account this Mac acts for on a server, as the server says.
    public struct Actor: Sendable, Equatable {
        public var isSuperAdmin: Bool
        public var granted: Set<String>

        public init(isSuperAdmin: Bool = false, granted: Set<String>) {
            self.isSuperAdmin = isSuperAdmin
            self.granted = granted
        }
    }

    public struct Vault: Sendable, Equatable {
        public var id: Int64
        public var name: String
        public var about: String
        /// The server lists it among those the account manages: it has a page.
        public var hasPage: Bool
        /// Its files open here.
        public var hasFiles: Bool
        /// The buckets that can be synced for themselves, of a vault that has several.
        public var buckets: [Bucket]

        public struct Bucket: Sendable, Equatable {
            public var id: Int64
            public var name: String
            public init(id: Int64, name: String) { (self.id, self.name) = (id, name) }
        }

        public init(id: Int64, name: String, about: String = "", hasPage: Bool = true, hasFiles: Bool = true, buckets: [Bucket] = []) {
            self.id = id
            self.name = name
            self.about = about
            self.hasPage = hasPage
            self.hasFiles = hasFiles
            self.buckets = buckets
        }
    }

    /// Anything with an id, a name and a word about it: an account, a group, a share link.
    public struct Named<ID: Hashable & Sendable>: Sendable, Equatable {
        public var id: ID
        public var name: String
        public var about: String
        public var words: String

        public init(id: ID, name: String, about: String = "", words: String = "") {
            self.id = id
            self.name = name
            self.about = about
            self.words = words
        }
    }

    public struct Trend: Sendable, Equatable {
        /// The series it leads with.
        public var key: String
        public var title: String
        /// Its latest value, in words.
        public var now: String?
        public var words: String

        public init(key: String, title: String, now: String? = nil, words: String = "") {
            self.key = key
            self.title = title
            self.now = now
            self.words = words
        }
    }

    public struct Server: Sendable, Equatable {
        public enum Standing: Sendable, Equatable {
            case online
            /// Not now, and why: the connection's word for it.
            case away(String)
            /// Never paired, or no longer: pairing is all there is to do. `again`: it was once.
            case unpaired(again: Bool)
            /// This build can't work with what it runs.
            case incompatible
        }

        public var id: NodeID
        public var name: String
        public var host: String
        public var standing: Standing
        /// What its sidebar lists.
        public var sections: [NodeSection] = []
        /// nil until the server says.
        public var actor: Actor?
        public var vaults: [Vault] = []
        public var people: [Named<Int64>] = []
        public var groups: [Named<Int64>] = []
        public var shares: [Named<String>] = []
        public var findings: [NodeDigest.Alert] = []
        /// What the Overview calls a finding, by ``HealthFindings/key(_:_:)``.
        public var findingNames: [String: String] = [:]
        public var trends: [Trend] = []
        public var hasVaultTrends = false
        /// Whether new share links can be made there; nil until it says.
        public var makesLinks: Bool?
        public var pairsDevices = false
        public var linksServers = false
        public var hasSetupGuide = false
        /// Vault keys without a backup.
        public var hasKeysToBackUp = false

        public init(id: NodeID, name: String, host: String = "", standing: Standing = .online) {
            self.id = id
            self.name = name
            self.host = host
            self.standing = standing
        }
    }

    /// This Mac's own vaults, while the app shows them.
    public struct Local: Sendable, Equatable {
        public struct Vault: Sendable, Equatable {
            public var uid: String
            public var name: String
            /// Its records can be looked through here (Finder doesn't have it).
            public var isBrowsable: Bool
            public init(uid: String, name: String, isBrowsable: Bool = true) { (self.uid, self.name, self.isBrowsable) = (uid, name, isBrowsable) }
        }

        public var vaults: [Vault]
        public var hasRoles: Bool
        /// A vault is being made: another waits.
        public var isCreating: Bool

        public init(vaults: [Vault], hasRoles: Bool = false, isCreating: Bool = false) {
            self.vaults = vaults
            self.hasRoles = hasRoles
            self.isCreating = isCreating
        }
    }

    public var servers: [Server]
    public var local: Local?
    /// Home's list of what needs a person, in its order.
    public var attention: [HomeDashboard.Attention] = []
    /// Vaulthalla Cloud's panes, while it shows: name in the app and title.
    public var cloud: [Named<String>] = []
    /// What each page is called.
    public var titles: [NodeSection: String] = [:]
    /// The remedies' links this build has a place for.
    public var openable: Set<String> = []
    /// Settings ▸ Security asks before people, keys and credentials show, and nobody has answered yet: they aren't named.
    public var isSensitiveShut = false
    public var canLock = false
    public var canRefresh = false
    public var canCheckForUpdates = false
    public var isSidebarHidden = false

    public init(servers: [Server] = [], local: Local? = nil) {
        self.servers = servers
        self.local = local
    }
}

/// Everything the palette finds, for what the viewer may see and do: what a role lacks isn't listed at all. The requirements are the
/// web console's (`nav.ts`, `palette/entries.ts`); the server decides every request regardless.
public enum PaletteCatalog {
    enum Requirement {
        case superAdmin
        case any([String])
        case prefix(String)

        func isMet(by actor: PaletteSource.Actor?) -> Bool {
            guard let actor else { return false }
            return switch self {
            case .superAdmin: actor.isSuperAdmin
            case .any(let permissions): permissions.contains(where: actor.granted.contains)
            case .prefix(let prefix): actor.granted.contains { $0 == prefix || $0.hasPrefix(prefix + ".") }
            }
        }

        static func one(_ permission: String) -> Requirement { .any([permission]) }
        /// Of oneself, a user or an admin.
        static func each(_ stem: String, _ what: String) -> Requirement { .any(["self", "user", "admin"].map { "\(stem).\($0).\(what)" }) }
    }

    private static let seesHealth = Requirement.one("admin.stats.view")
    private static let seesUsers = Requirement.any(["admin.identities.users.view", "admin.identities.admins.view"])
    private static let seesGroups = Requirement.one("admin.identities.groups.view")
    private static let seesRoles = Requirement.any(["admin.roles.admin.view", "admin.roles.vault.view"])

    /// What a page asks of the viewer; nil for the ones everybody has.
    static func requirement(of section: NodeSection) -> Requirement? {
        switch section {
        case .overview, .files, .shares, .sync, .syncConflicts, .recoveryKeys, .devices: nil
        case .vaults: .each("admin.vaults", "view")
        case .mirroredVaults, .cost, .email: .superAdmin
        case .credentials: .prefix("admin.keys.api")
        case .lockboxes: .any(["admin.lockbox.use", "admin.lockbox.manage_all"])
        case .access: .any(["admin.identities.users.view", "admin.identities.admins.view", "admin.identities.groups.view",
                            "admin.roles.admin.view", "admin.roles.vault.view"])
        case .s3Gateway: .one("admin.s3_gateway.view")
        case .audit: .one("admin.audits.view")
        }
    }

    private static func words(of section: NodeSection) -> String {
        switch section {
        case .overview: "health dashboard stats status connection"
        case .files: "browse upload download"
        case .vaults: "storage buckets local s3"
        case .mirroredVaults: "mirror copy takeover linked"
        case .credentials: "provider api keys s3 r2 aws backblaze"
        case .shares: "links public"
        case .lockboxes: "credentials password request client one-time sealed secret"
        case .access: "users groups roles permissions rbac people"
        case .sync: "upload progress copies buckets providers s3"
        case .syncConflicts: "resolve keep local remote s3"
        case .cost: "budget pricing spend"
        case .s3Gateway: "endpoint keys client"
        case .audit: "audit log hipaa compliance events sign-in history"
        case .email: "operator notifications alerts"
        case .recoveryKeys: "1password key backup"
        case .devices: "pair paired desktop mac revoke remote"
        }
    }

    public static func entries(_ source: PaletteSource) -> [PaletteEntry] {
        findings(source) + pages(source) + source.servers.flatMap { server($0, source) } + local(source.local) + actions(source) + settings
    }

    // MARK: The app

    private static func pages(_ source: PaletteSource) -> [PaletteEntry] {
        var out = [
            PaletteEntry("page|home", .page, "Home", words: "map start overview", weight: 8, target: .home),
            PaletteEntry("page|nodes", .page, "All Nodes", detail: "Every server", words: "servers fleet dashboard", weight: 8, target: .allNodes),
        ]
        if !source.servers.isEmpty {
            out.append(PaletteEntry("page|keys", .page, "Recovery Keys", detail: "Every server", words: "1password key backup", weight: 8,
                                    target: .allRecoveryKeys))
        }
        out += source.cloud.map {
            PaletteEntry("cloud|\($0.id)", .page, $0.name, detail: "Vaulthalla Cloud", words: "cloud managed", weight: 4, target: .cloud($0.id))
        }
        return out
    }

    private static let settings: [PaletteEntry] = [
        (PaletteSettings.general, "General", "menu bar open at login updates keep signed in"),
        (.security, "Security", "lock touch id password sensitive idle"),
        (.notifications, "Notifications", "alerts mute"),
        (.agents, "Agents", "ai claude codex mcp bridge apps"),
        (.onePassword, "1Password", "key backup account"),
        (.finder, "Finder", "vaults in finder extension"),
        (.about, "About", "version licence license"),
    ].map { pane, title, words in
        PaletteEntry("settings|\(pane.rawValue)", .setting, title, detail: "Settings", words: words + " preferences", weight: -10, target: .settings(pane))
    }

    // MARK: What needs a person

    private static func findings(_ source: PaletteSource) -> [PaletteEntry] {
        var out: [PaletteEntry] = [], seen: Set<String> = []
        func add(_ entry: PaletteEntry) { if seen.insert(entry.id).inserted { out.append(entry) } }
        for item in source.attention {
            switch item.target {
            case .finding(let node, let alert):
                add(finding(alert, on: node, name: item.subject, source))
            case .node(let node), .pair(let node), .sync(let node), .mirrors(let node):
                let name = source.servers.first { $0.id == node }?.name
                add(PaletteEntry("attention|\(item.id)", .finding, name == nil || name == item.subject ? item.title : "\(item.subject): \(item.title)",
                                 detail: item.message, place: name ?? item.subject, node: node, words: "problem warning", weight: 2,
                                 target: .attention(item.target), tone: item.tone, needsAttention: true))
            case .thisMacVaults, .cloudStorage, .recoveryKeys:
                let isLocal = item.space == .thisMac
                add(PaletteEntry("attention|\(item.id)", .finding, isLocal && item.subject != "This Mac" ? "\(item.subject): \(item.title)" : item.title,
                                 detail: item.message, place: isLocal ? "This Mac" : nil, words: "problem warning", weight: 2,
                                 target: .attention(item.target), tone: item.tone, needsAttention: true))
            }
        }
        // And the ones somebody has seen to already, or that only inform.
        for server in source.servers where server.standing == .online && seesHealth.isMet(by: server.actor) {
            for alert in server.findings { add(finding(alert, on: server.id, name: server.name, source, attention: false)) }
        }
        return out
    }

    private static func finding(_ alert: NodeDigest.Alert, on node: NodeID, name: String, _ source: PaletteSource, attention: Bool = true) -> PaletteEntry {
        let remedy = alert.remedies.lazy.compactMap { remedy in
            remedy.href.flatMap { source.openable.contains($0) ? PaletteEntry.Second(remedy.label, .remedy(node, $0)) : nil }
        }.first
        let state: String? = switch alert.state {
        case .active: nil
        case .acknowledged: "Acknowledged"
        case .silenced: "Silenced"
        }
        let key = HealthFindings.key(alert.code, alert.subject)
        let title = source.servers.first { $0.id == node }?.findingNames[key] ?? alert.title
        return PaletteEntry("finding|\(node.rawValue)|\(alert.id)", .finding, title,
                            detail: [state, alert.message].compactMap(\.self).joined(separator: ". "), place: name, node: node,
                            words: "health finding problem \(alert.title) \(alert.area.title)", weight: attention ? 2 : -8,
                            target: .finding(node, key), second: remedy,
                            tone: HomeDashboard.tone(severity: alert.severity), needsAttention: attention)
    }

    // MARK: A server

    private static func server(_ server: PaletteSource.Server, _ source: PaletteSource) -> [PaletteEntry] {
        let key = server.id.rawValue
        func entry(_ id: String, _ kind: PaletteEntry.Kind, _ title: String, _ detail: String? = nil, words: String = "", weight: Double = 0,
                   _ target: PaletteTarget, second: PaletteEntry.Second? = nil) -> PaletteEntry {
            PaletteEntry("\(id)|\(key)", kind, title, detail: detail?.isEmpty == true ? nil : detail, place: server.name, node: server.id,
                         words: words, weight: weight, target: target, second: second)
        }
        let standing = switch server.standing {
        case .online: "Online"
        case .away(let word): word
        case .unpaired(let again): again ? "No longer paired" : "Not paired"
        case .incompatible: "Needs an update"
        }
        var out = [PaletteEntry("server|\(key)", .server, server.name, detail: standing, place: server.host.isEmpty ? nil : server.host,
                                node: server.id, words: "server node", weight: 7, target: .server(server.id))]
        switch server.standing {
        case .unpaired, .incompatible: return out
        case .online, .away: break
        }
        let actor = server.actor
        func may(_ requirement: Requirement) -> Bool { requirement.isMet(by: actor) }

        for section in server.sections where requirement(of: section)?.isMet(by: actor) ?? true {
            guard section != .access else { continue }
            out.append(entry("page|\(section.rawValue)", .page, source.titles[section] ?? section.rawValue, words: words(of: section), weight: 8,
                             .page(server.id, section)))
        }
        if server.sections.contains(.overview), may(seesHealth) {
            for (page, title, words) in [("runtime", "Runtime", "threads memory database sessions"), ("filesystem", "Filesystem", "fuse mount cache"),
                                         ("storage", "Storage", "disk space used trash"), ("activity", "Activity", "events operations trends failures queue")] {
                out.append(entry("health|\(page)", .page, title, "Health", words: words, weight: 4, .health(server.id, page)))
            }
        }
        if server.sections.contains(.access) {
            for (page, title, requirement, words) in [(PaletteAccess.users, "Users", seesUsers, "people accounts"), (.groups, "Groups", seesGroups, "people members"),
                                                      (.roles, "Roles", seesRoles, "permissions rbac")] where may(requirement) {
                out.append(entry("access|\(page.rawValue)", .page, title, "Access", words: words, weight: 7, .access(server.id, page)))
            }
        }

        let trendsVaults = server.hasVaultTrends
        for vault in server.vaults {
            if vault.hasPage {
                out.append(entry("vault|\(vault.id)", .vault, vault.name, vault.about, words: "vault overview usage", weight: 7, .vault(server.id, vault.id),
                                 second: vault.hasFiles ? .init("files", .files(server.id, vault.id)) : nil))
                if trendsVaults {
                    out.append(entry("vaultTrends|\(vault.id)", .trend, "\(vault.name) trends", "Vault", words: "chart history stored changes synced", weight: -25,
                                     .vaultTrends(server.id, vault.id)))
                }
            } else if vault.hasFiles {
                out.append(entry("vault|\(vault.id)", .vault, vault.name, "Files", words: "vault browse open \(vault.about)", weight: 7, .files(server.id, vault.id)))
            }
        }
        if may(seesHealth) {
            for trend in server.trends {
                out.append(entry("trend|\(trend.key)", .trend, trend.title, trend.now, words: "chart metric history \(trend.words)", weight: -2, .trend(server.id, trend.key)))
            }
        }
        if !source.isSensitiveShut {
            if may(seesUsers) {
                out += server.people.map { entry("user|\($0.id)", .person, $0.name, $0.about, words: "user account \($0.words)", .person(server.id, $0.id)) }
            }
            if may(seesGroups) {
                out += server.groups.map { entry("group|\($0.id)", .group, $0.name, $0.about, words: "group \($0.words)", .group(server.id, $0.id)) }
            }
        }
        out += server.shares.map { entry("share|\($0.id)", .share, $0.name, $0.about, words: "link \($0.words)", weight: -5, .share(server.id, $0.id)) }
        return out
    }

    // MARK: This Mac

    private static func local(_ local: PaletteSource.Local?) -> [PaletteEntry] {
        guard let local else { return [] }
        return [PaletteEntry("page|thisMac", .page, "Vaults", place: "This Mac", words: "local own desktop", weight: 8, target: .thisMac)]
            + local.vaults.map {
                PaletteEntry("local|\($0.uid)", .vault, $0.name, place: "This Mac", words: "vault local", weight: 7, target: .thisMac,
                             second: $0.isBrowsable ? .init("browse", .browseLocal($0.uid)) : nil)
            }
    }

    // MARK: What can be done

    private static func actions(_ source: PaletteSource) -> [PaletteEntry] {
        func app(_ id: String, _ title: String, _ words: String, weight: Double = 5, keys: String? = nil, _ action: PaletteAction) -> PaletteEntry {
            PaletteEntry("do|\(id)", .action, title, words: words, weight: weight, target: .run(action), keys: keys)
        }
        var out: [PaletteEntry] = []
        for server in source.servers { out += actions(server, source) }
        if let local = source.local {
            func mac(_ id: String, _ title: String, _ words: String, _ action: PaletteAction) -> PaletteEntry {
                PaletteEntry("do|\(id)", .action, title, place: "This Mac", words: words, weight: 5.5, target: .run(action))
            }
            if !local.isCreating { out.append(mac("localVault", "New Vault", "create add bucket local", .newLocalVault)) }
            out.append(mac("localRecover", "Recover a Vault", "kit bucket restore", .recoverLocalVault))
            if local.hasRoles { out.append(mac("localRoles", "AI App Roles", "agents permissions", .localRoles)) }
        }
        out.append(app("addNode", "Add Node", "new server pair connect", weight: 6, keys: "⌘N", .addNode))
        if source.servers.contains(where: { $0.linksServers && Requirement.superAdmin.isMet(by: $0.actor) }) {
            out.append(app("link", "Link Servers", "pair peer connect mirror", .linkServers))
        }
        if source.isSensitiveShut {
            out.append(app("unlockSensitive", "Unlock People, Keys and Credentials", "users groups access touch id show sensitive lockboxes", .unlockSensitive))
        }
        if source.canRefresh { out.append(app("refresh", "Refresh", "reload update now", weight: 3, keys: "⌘R", .refresh)) }
        out.append(app("sidebar", source.isSidebarHidden ? "Show Sidebar" : "Hide Sidebar", "toggle panel", weight: 2, keys: "⌥⌘S", .toggleSidebar))
        out.append(app("settings", "Settings", "preferences options", weight: 4, keys: "⌘,", .openSettings))
        if source.canLock { out.append(app("lock", "Lock Vaulthalla", "screen touch id hide", keys: "⌃⌘L", .lock)) }
        if source.canCheckForUpdates { out.append(app("updates", "Check for Updates", "version new", weight: 2, .checkForUpdates)) }
        out.append(app("report", "Report a Problem", "bug help support feedback", weight: 2, .reportProblem))
        return out
    }

    private static func actions(_ server: PaletteSource.Server, _ source: PaletteSource) -> [PaletteEntry] {
        let node = server.id
        var out: [PaletteEntry] = []
        func add(_ id: String, _ title: String, _ words: String, detail: String? = nil, weight: Double = 6, _ action: PaletteAction) {
            out.append(PaletteEntry("do|\(id)|\(node.rawValue)", .action, title, detail: detail, place: server.name, node: node, words: words,
                                    weight: weight, target: .run(action)))
        }
        switch server.standing {
        case .unpaired(let again):
            add("pair", again ? "Pair Again" : "Pair This Mac", "connect server code", .pair(node))
            return out
        case .away:
            add("retry", "Retry Connection", "connect reach offline", weight: 4, .retryConnection(node))
            return out
        case .incompatible: return out
        case .online: break
        }
        func may(_ requirement: Requirement) -> Bool { requirement.isMet(by: server.actor) }
        let has = Set(server.sections)
        if has.contains(.vaults), may(.each("admin.vaults", "create")) { add("vault", "New Vault", "create add bucket storage", weight: 8, .newVault(node)) }
        if has.contains(.shares), server.makesLinks == true { add("share", "New Share Link", "create add send public", weight: 7, .newShare(node)) }
        if has.contains(.lockboxes), may(.one("admin.lockbox.use")) { add("lockbox", "New Lockbox", "ask password secret client", .newLockbox(node)) }
        if has.contains(.access) {
            if may(.any(["admin.identities.users.add", "admin.identities.admins.add"])) { add("user", "New User", "create add invite account person", .newUser(node)) }
            if may(.one("admin.identities.groups.add")) { add("group", "New Group", "create add", .newGroup(node)) }
            if may(.one("admin.roles.admin.add")) { add("adminRole", "New Admin Role", "create add permissions", weight: 4, .newAdminRole(node)) }
            if may(.one("admin.roles.vault.add")) { add("vaultRole", "New Vault Role", "create add permissions", weight: 4, .newVaultRole(node)) }
        }
        if has.contains(.credentials), may(.each("admin.keys.api", "create")) {
            add("credential", "Add Credential", "provider aws s3 r2 backblaze key new", .addCredential(node))
        }
        if has.contains(.devices), server.pairsDevices { add("device", "Pair Another Device", "desktop mac connect add", .pairDevice(node)) }
        if server.linksServers, may(.superAdmin) { add("accept", "Accept a Link Request", "pair peer server code", weight: 4, .acceptLink(node)) }
        if has.contains(.recoveryKeys), server.hasKeysToBackUp { add("backUp", "Back Up Now", "1password vault keys", detail: "Recovery Keys", .backUpKeys(node)) }
        if server.hasSetupGuide { add("guide", "Open Setup Guide", "start questions settings", weight: 3, .setupGuide(node)) }
        if may(.each("admin.vaults", "edit")) {
            for vault in server.vaults where vault.hasPage {
                for bucket in vault.buckets {
                    add("sync|\(vault.id)|\(bucket.id)", "Sync Now", "upload bucket copy", detail: "\(vault.name) with \(bucket.name)", weight: 5,
                        .syncBucket(node, vault: vault.id, bucket: bucket.id))
                }
            }
        }
        return out
    }
}
