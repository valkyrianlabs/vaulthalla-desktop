public import Foundation
public import VHCloud
public import VHCore
public import VHNodes
public import VHVault

/// What the app's opening page (Home) shows, from what the app already holds: this Mac's own vaults (the local space of
/// design/lite-node.md) and the paired servers' figures (``FleetSummary``, the same answers All Nodes and the menu bar
/// read). It asks nothing itself. Every rule the page follows lives here: when it greets instead of summing up, what
/// each part says, and what needs attention across both spaces, most pressing first.
///
/// The page is app-level composition: it may see both spaces, and nothing in either space links it.
public struct HomeDashboard: Sendable, Equatable {
    /// How a line reads, for the app's status colours. Only what the nodes or this Mac's vaults report sets one.
    public enum Tone: Int, Sendable, Hashable, Comparable {
        case danger, warn, info, ok, neutral

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    // MARK: Inputs

    /// This Mac's own vaults, as the app holds them. Present only while Desktop-held vaults are on
    /// (``DesktopVaultsFeature``) and the app shows the This Mac section; nil otherwise, and the page then says
    /// nothing about them.
    public struct Local: Sendable, Equatable {
        /// The vaults this Mac holds (not the ones it stopped holding).
        public var vaults: [LocalVault]
        /// Vaults the account holder placed on this Mac that wait for Sync on This Mac.
        public var waitingToSync: Int
        /// The last thing that went wrong with this Mac's vaults, in words.
        public var problem: String?

        public init(vaults: [LocalVault], waitingToSync: Int = 0, problem: String? = nil) {
            self.vaults = vaults
            self.waitingToSync = waitingToSync
            self.problem = problem
        }
    }

    public struct LocalVault: Sendable, Equatable, Identifiable {
        public enum Storage: Sendable, Hashable {
            /// Vaulthalla Cloud managed storage.
            case managed
            /// The person's own storage account (the vault left managed storage, or was made in their own bucket).
            case ownAccount
        }

        /// Who can recover its key without this Mac.
        public enum Recovery: Sendable, Hashable {
            /// The account recovery key (Vaulthalla Cloud).
            case accountKey
            /// Its own recovery kit, saved in 1Password.
            case kitInOnePassword
            /// Its own recovery kit, saved by the person (a file they keep).
            case kitKeptByYou
            /// Its own recovery kit, saved, but the vault's creation isn't finished: the envelope the kit opens isn't
            /// confirmed in its storage yet, so the kit doesn't cover it yet.
            case kitNotInStorageYet
        }

        public var uid: String
        public var name: String
        public var storage: Storage
        public var recovery: Recovery
        /// Finder shows it: the File Provider extension runs its engine, so the app has no session state for it.
        public var shownInFinder: Bool
        /// Its session's state here; nil while it isn't open in the app.
        public var state: DesktopVaultSession.State?
        /// Changes made on this Mac not sent yet.
        public var unpublished: Bool
        /// The app's sentence about it (``DesktopVaultSession/Status/sentence``), for the row's detail.
        public var sentence: String?
        /// The person's own bucket, by name, when this Mac knows it.
        public var bucket: String?
        /// Bytes per second to and from its storage, as Finder's transfers measure them; nil while nothing moves.
        public var up: Double?
        public var down: Double?

        public var id: String { uid }

        public init(uid: String, name: String, storage: Storage, recovery: Recovery = .accountKey, shownInFinder: Bool = false,
                    state: DesktopVaultSession.State? = nil, unpublished: Bool = false, sentence: String? = nil,
                    bucket: String? = nil, up: Double? = nil, down: Double? = nil) {
            self.bucket = bucket
            self.up = up
            self.down = down
            self.uid = uid
            self.name = name
            self.storage = storage
            self.recovery = recovery
            self.shownInFinder = shownInFinder
            self.state = state
            self.unpublished = unpublished
            self.sentence = sentence
        }
    }

    /// One saved node, as the menu bar judges it (``FleetSummary/Member``: reachability after the grace period, and its
    /// figures), with what only the app knows about it.
    public struct Server: Sendable, Hashable {
        public var member: FleetSummary.Member
        /// Paired, but its session gave up for good (key missing, unannounced server key): only pairing again helps.
        public var needsPairingAgain: Bool
        /// Why this build can't work with it (no protocol version in common), in words; nil when it can.
        public var incompatibility: String?

        public init(_ member: FleetSummary.Member, needsPairingAgain: Bool = false, incompatibility: String? = nil) {
            self.member = member
            self.needsPairingAgain = needsPairingAgain
            self.incompatibility = incompatibility
        }
    }

    // MARK: Outputs

    /// Set instead of the summaries when nothing is paired and this Mac holds no vault: a short greeting and the actions
    /// that start things, never empty panels or zeros.
    public var welcome: Welcome?
    /// This Mac's vaults; nil while Desktop-held vaults are off, and while the page greets.
    public var thisMac: ThisMac?
    /// The saved nodes; nil when there are none, and while the page greets.
    public var servers: Servers?
    /// What needs a person across both spaces, most pressing first; this Mac's own before the servers' at the same tone.
    public var attention: [Attention]
    /// One or two sentences under the page title.
    public var headline: String

    public struct Welcome: Sendable, Hashable {
        /// Saved nodes this Mac hasn't paired with yet: each gets Pair This Mac.
        public var unpaired: [NodeRef]
        /// This Mac's own vault space is on (the This Mac section shows): the greeting may point there.
        public var offersThisMac: Bool
        /// This Mac's own Vaulthalla server is being set up without a code.
        public var connectingToLocalServer: Bool
    }

    public struct NodeRef: Sendable, Hashable, Identifiable {
        public var id: NodeID
        public var name: String
    }

    public struct ThisMac: Sendable, Hashable {
        /// Needing attention first, then by name.
        public var vaults: [VaultRow]
        /// "2 vaults", "No vaults yet".
        public var headline: String
        /// "All up to date", "1 needs attention"; nil when there is nothing to add.
        public var detail: String?
        public var tone: Tone?
        public var managedCount: Int
        public var ownAccountCount: Int
        public var inFinderCount: Int
        public var waitingToSync: Int
    }

    public struct VaultRow: Sendable, Hashable, Identifiable {
        public var uid: String
        public var name: String
        /// Where its files are stored: "Vaulthalla Cloud" or "Your own storage".
        public var storedIn: String
        /// Who recovers it without this Mac: "Recovery key", "Kit in 1Password" or "Kit you keep".
        public var recoveredBy: String
        /// "In Finder" while Finder shows it.
        public var place: String?
        /// A short state: "Up to date", "Needs your key".
        public var status: String
        public var tone: Tone
        public var needsAttention: Bool
        public var sentence: String?

        public var id: String { uid }
    }

    public struct Servers: Sendable, Hashable {
        /// The menu bar's one line for the fleet ("3 nodes, all healthy"), with what is behind it.
        public var status: FleetStatus
        public var nodeCount: Int
        public var onlineCount: Int
        public var pairedCount: Int
        public var unpairedCount: Int
        /// Paired nodes that aren't online.
        public var unreachableCount: Int
        /// Vaults on the nodes that reported storage; nil while none did.
        public var vaultCount: Int?
        public var usedBytes: Int64?
        /// Nodes that reported storage, of ``nodeCount``.
        public var storageReporting: Int
        /// Open sync conflicts on the nodes that reported them; nil while none did.
        public var openConflicts: Int64?
        /// In sidebar order.
        public var rows: [ServerRow]
    }

    public struct ServerRow: Sendable, Hashable, Identifiable {
        public enum Health: Sendable, Hashable {
            /// Not connected: nothing current to say.
            case notConnected
            case checking
            /// The paired account may not read the node's health.
            case notShared
            /// The node's Vaulthalla doesn't report health.
            case notReported
            case failed(String)
            /// The daemon's overall status and its counts (unattended where the node reports them).
            case reported(severity: String, errors: Int64, warnings: Int64)
        }

        public enum Action: Sendable, Hashable { case pair, pairAgain }

        public var id: NodeID
        public var name: String
        public var reachability: FleetSummary.Reachability
        public var health: Health
        public var vaultCount: Int?
        public var usedBytes: Int64?
        public var openConflicts: Int64?
        public var needsAttention: Bool
        /// Pair This Mac or Pair Again, when that is what the node needs.
        public var action: Action?
        public var incompatibility: String?
    }

    public struct Attention: Sendable, Hashable, Identifiable {
        public enum Space: Sendable, Hashable { case thisMac, servers }

        /// Where following it goes.
        public enum Target: Sendable, Hashable {
            case thisMacVaults
            /// Vaulthalla Cloud ▸ Storage: the account's vaults this Mac doesn't hold, where one placed here waits for
            /// Sync on This Mac (design/lite-node.md, step 5).
            case cloudStorage
            case node(NodeID)
            case pair(NodeID)
            case finding(NodeID, NodeDigest.Alert)
            /// Recovery Keys across every node.
            case recoveryKeys
            /// A server's Sync or Mirrored Vaults page.
            case sync(NodeID)
            case mirrors(NodeID)
        }

        public var id: String
        public var space: Space
        public var tone: Tone
        /// The vault or node it is about.
        public var subject: String
        public var title: String
        public var message: String?
        public var target: Target
    }

    // MARK: Building

    /// With what the map found in the links (``HomeRealm/trouble``): "All is well" never stands beside a stalled one.
    public func including(_ trouble: [Attention]) -> HomeDashboard {
        var out = self
        out.attention = (attention + trouble).enumerated().sorted { ($0.element.tone, $0.offset) < ($1.element.tone, $1.offset) }.map(\.element)
        return out
    }

    /// `local`: nil while Desktop-held vaults are off. `servers`: every saved node, in sidebar order. `muted`: nodes whose
    /// notifications are off (the fleet line leaves them out, as the menu bar does). `keysNeedingAttention`: recovery keys
    /// the Recovery Keys page marks (not backed up, a backup that failed a check).
    public init(local: Local?, servers: [Server], muted: Set<NodeID> = [], settingUpLocalServer: Bool = false,
                keysNeedingAttention: Int = 0) {
        let paired = servers.filter { $0.member.reachability != .notPaired }
        let held = local?.vaults ?? []
        let waiting = local?.waitingToSync ?? 0

        if paired.isEmpty, held.isEmpty, waiting == 0 {
            welcome = Welcome(unpaired: servers.map { NodeRef(id: $0.member.id, name: $0.member.name) },
                              offersThisMac: local != nil, connectingToLocalServer: settingUpLocalServer)
            thisMac = nil
            self.servers = nil
            attention = local?.problem.map { [Self.problemItem($0)] } ?? []
            headline = local == nil ? "Vaulthalla Desktop manages your Vaulthalla servers from this Mac."
                : "Vaulthalla Desktop keeps vaults on this Mac and manages your Vaulthalla servers."
            return
        }
        welcome = nil

        var items: [(order: Int, item: Attention)] = []
        if let local {
            let summary = Self.thisMac(local)
            thisMac = summary
            for row in summary.vaults where row.needsAttention {
                items.append((items.count, Attention(id: "vault|\(row.uid)", space: .thisMac, tone: row.tone,
                                                     subject: row.name, title: row.status, message: row.sentence,
                                                     target: .thisMacVaults)))
            }
            if local.waitingToSync > 0 {
                let n = local.waitingToSync
                items.append((items.count, Attention(
                    id: "vault|waiting", space: .thisMac, tone: .info, subject: "This Mac",
                    title: n == 1 ? "A vault waits to sync on this Mac" : "\(n) vaults wait to sync on this Mac",
                    message: "Placed here from your account. Choose Sync on This Mac in Vaulthalla Cloud \u{25B8} Storage to start.",
                    target: .cloudStorage)))
            }
            if let problem = local.problem { items.append((items.count, Self.problemItem(problem))) }
        } else {
            thisMac = nil
        }

        if servers.isEmpty {
            self.servers = nil
        } else {
            let summary = Self.servers(servers, muted: muted)
            self.servers = summary
            for server in servers {
                if let item = Self.nodeItem(server) { items.append((items.count, item)) }
            }
            // A lost key outranks a warning about a cache: before the findings of the same tone.
            if keysNeedingAttention > 0 {
                let one = keysNeedingAttention == 1
                items.append((items.count, Attention(
                    id: "keys", space: .servers, tone: .warn, subject: "Recovery Keys",
                    title: one ? "1 recovery key needs attention" : "\(keysNeedingAttention) recovery keys need attention",
                    message: "Without a backup of its key, a vault can't be recovered if its server is lost.",
                    target: .recoveryKeys)))
            }
            // Findings only from nodes that are online now: an unreachable node is listed as such, its last answer is
            // not current. Acknowledged and silenced findings ask for no one; info is not attention.
            for server in servers where server.member.reachability == .online {
                guard let health = server.member.digest.health.value else { continue }
                for alert in health.alerts where !alert.isAttended {
                    let tone = Self.tone(severity: alert.severity)
                    guard tone == .danger || tone == .warn else { continue }
                    items.append((items.count, Attention(
                        id: "finding|\(server.member.id.rawValue)|\(alert.id)", space: .servers, tone: tone,
                        subject: server.member.name, title: alert.title, message: alert.message,
                        target: .finding(server.member.id, alert))))
                }
            }
        }

        attention = items.sorted { lhs, rhs in
            lhs.item.tone != rhs.item.tone ? lhs.item.tone < rhs.item.tone : lhs.order < rhs.order
        }.map(\.item)
        headline = [thisMac.map(Self.sentence), self.servers.map { Self.sentence($0.status) }]
            .compactMap { $0 }.joined(separator: " ")
    }

    // MARK: This Mac

    static func thisMac(_ local: Local) -> ThisMac {
        let rows = local.vaults.map(row).enumerated().sorted { lhs, rhs in
            if lhs.element.needsAttention != rhs.element.needsAttention { return lhs.element.needsAttention }
            let order = lhs.element.name.localizedStandardCompare(rhs.element.name)
            return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedAscending
        }.map(\.element)
        let attention = rows.filter(\.needsAttention)
        let count = rows.count
        let detail: String?
        let tone: Tone?
        if let worst = attention.map(\.tone).min() {
            detail = attention.count == 1 ? "1 needs attention" : "\(attention.count) need attention"
            tone = worst
        } else if count == 0 {
            detail = local.waitingToSync > 0 ? nil : "Vaults you make here keep their keys on this Mac."
            tone = nil
        } else if rows.allSatisfy({ $0.status == upToDate }) {
            detail = count == 1 ? "Up to date" : "All up to date"
            tone = .ok
        } else {
            detail = nil
            tone = nil
        }
        return ThisMac(
            vaults: rows, headline: count == 0 ? "No vaults yet" : count == 1 ? "1 vault" : "\(count) vaults",
            detail: detail, tone: tone,
            managedCount: local.vaults.filter { $0.storage == .managed }.count,
            ownAccountCount: local.vaults.filter { $0.storage == .ownAccount }.count,
            inFinderCount: local.vaults.filter(\.shownInFinder).count, waitingToSync: local.waitingToSync)
    }

    static let upToDate = "Up to date"

    /// A vault's short state, its tone, and whether it needs a person: waiting for its key, paused, refused, stopped
    /// or needing an update. Opening, syncing and waiting for storage the cloud is preparing settle on their own.
    static func row(_ vault: LocalVault) -> VaultRow {
        let (status, tone, attention): (String, Tone, Bool) = switch vault.state {
        case nil: vault.shownInFinder ? ("Synced by Finder", .neutral, false) : ("Not open yet", .neutral, false)
        case .opening?: ("Opening", .info, false)
        case .waitingForStorage?: ("Waiting for its storage", .info, false)
        case .syncing?: ("Syncing", .info, false)
        case .upToDate?: vault.unpublished ? ("Changes waiting to be sent", .info, false) : (upToDate, .ok, false)
        case .paused?: ("Paused", .warn, true)
        case .needsUpdate?: ("Needs a newer Vaulthalla", .warn, true)
        case .refusedRoot?: ("Paused: storage refused", .danger, true)
        case .stopped?: ("No longer synced here", .warn, true)
        case .needsOwnKey(.refused)?: ("Key refused", .danger, true)
        case .needsOwnKey?: ("Needs your key", .warn, true)
        case .keyMissing?: ("Key missing in storage", .danger, true)
        }
        let recoveredBy = switch vault.recovery {
        case .accountKey: "Recovery key"
        case .kitInOnePassword: "Kit in 1Password"
        case .kitKeptByYou: "Kit you keep"
        case .kitNotInStorageYet: "Kit: not covering it yet"
        }
        return VaultRow(uid: vault.uid, name: vault.name,
                        storedIn: vault.storage == .managed ? "Vaulthalla Cloud" : "Your own storage",
                        recoveredBy: recoveredBy,
                        place: vault.shownInFinder ? "In Finder" : nil, status: status, tone: tone,
                        needsAttention: attention, sentence: vault.sentence)
    }

    static func sentence(_ mac: ThisMac) -> String {
        let count = mac.vaults.count
        if count == 0 { return "This Mac holds no vaults yet." }
        return count == 1 ? "This Mac holds 1 vault." : "This Mac holds \(count) vaults."
    }

    static func problemItem(_ problem: String) -> Attention {
        Attention(id: "vault|problem", space: .thisMac, tone: .warn, subject: "This Mac", title: "Something went wrong",
                  message: problem, target: .thisMacVaults)
    }

    // MARK: Servers

    static func servers(_ servers: [Server], muted: Set<NodeID>) -> Servers {
        let members = servers.map(\.member)
        let fleet = FleetSummary(members)
        let reportedConflicts = members.compactMap(\.digest.conflicts.value)
        return Servers(
            status: FleetStatus(members, muted: muted), nodeCount: fleet.nodeCount, onlineCount: fleet.onlineCount,
            pairedCount: fleet.nodeCount - fleet.unpairedCount, unpairedCount: fleet.unpairedCount,
            unreachableCount: fleet.unreachableCount,
            vaultCount: fleet.storageReporting > 0 ? fleet.vaultCount : nil,
            usedBytes: fleet.storageReporting > 0 ? fleet.usedBytes : nil, storageReporting: fleet.storageReporting,
            openConflicts: reportedConflicts.isEmpty ? nil : reportedConflicts.reduce(0, +),
            rows: servers.map(row))
    }

    static func row(_ server: Server) -> ServerRow {
        let member = server.member, digest = member.digest
        let health: ServerRow.Health = switch (member.reachability, digest.health) {
        case (.online, .value(let h)):
            .reported(severity: h.severity, errors: h.unattendedErrorCount ?? h.errorCount,
                      warnings: h.unattendedWarningCount ?? h.warningCount)
        case (.online, .loading): .checking
        case (.online, .denied): .notShared
        case (.online, .unsupported): .notReported
        case (.online, .failed(let why)): .failed(why)
        default: .notConnected
        }
        let action: ServerRow.Action? = member.reachability == .notPaired ? .pair
            : member.reachability == .revoked || server.needsPairingAgain ? .pairAgain : nil
        let errors = member.reachability == .online && digest.health.value?.needsErrorAttention == true
        return ServerRow(
            id: member.id, name: member.name, reachability: member.reachability, health: health,
            vaultCount: digest.storage.value?.vaultCount, usedBytes: digest.storage.value?.usedBytes,
            openConflicts: digest.conflicts.value,
            needsAttention: errors || action == .pairAgain || member.reachability == .offline
                || server.incompatibility != nil,
            action: action, incompatibility: server.incompatibility)
    }

    /// What a node itself needs, before its findings: this Mac lost it (revoked, or pairing again), it is unreachable past
    /// the grace period, or this build can't work with it.
    static func nodeItem(_ server: Server) -> Attention? {
        let member = server.member
        let id = "node|\(member.id.rawValue)"
        if member.reachability == .revoked {
            return Attention(id: id, space: .servers, tone: .danger, subject: member.name,
                             title: "No longer accepts this Mac", message: "Pair again to manage it from here.",
                             target: .pair(member.id))
        }
        if server.needsPairingAgain {
            return Attention(id: id, space: .servers, tone: .danger, subject: member.name, title: "Needs pairing again",
                             message: "This Mac can't reach it with its key any more.", target: .pair(member.id))
        }
        if let why = server.incompatibility {
            return Attention(id: id, space: .servers, tone: .warn, subject: member.name, title: "Needs an update",
                             message: why, target: .node(member.id))
        }
        if member.reachability == .offline {
            return Attention(id: id, space: .servers, tone: .warn, subject: member.name, title: "Unreachable",
                             message: "Not reachable from this Mac right now.", target: .node(member.id))
        }
        return nil
    }

    /// The menu bar's line as a sentence ("3 nodes, all healthy."); what is behind it shows with the servers.
    static func sentence(_ status: FleetStatus) -> String {
        let line = status.headline
        return line.hasSuffix(".") || line.hasSuffix("\u{2026}") ? line : line + "."
    }

    /// The daemon's severities as tones, the app's mapping (StatusTone) for the ones attention needs.
    static func tone(severity: String) -> Tone {
        switch severity.lowercased() {
        case "error", "critical", "failed": .danger
        case "warning", "warn", "degraded": .warn
        case "info": .info
        case "healthy", "ok": .ok
        default: .neutral
        }
    }
}
