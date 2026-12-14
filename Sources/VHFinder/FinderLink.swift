public import Foundation
public import VHCore
public import VHReplica

/// What Desktop remembers about its vaults' File Provider domains between reads of the system's list: each domain it
/// has seen and whether it was ever on, and the domains that went away without Desktop removing them. The system's
/// list stays the truth (``FinderLinkStatus/resolve(_:domains:pending:ledger:)``); the ledger only tells "never added"
/// from "removed or turned off outside Desktop", which the list alone can't.
public struct FinderLinkLedger: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var displayName: String
        /// Whether the domain was ever allowed and active while Desktop looked.
        public var wasActive: Bool
        /// The last read that listed it.
        public var lastSeen: Date

        public init(displayName: String, wasActive: Bool, lastSeen: Date) {
            self.displayName = displayName
            self.wasActive = wasActive
            self.lastSeen = lastSeen
        }
    }

    /// Desktop's vault domains in the last read, by identifier.
    public private(set) var seen: [String: Entry] = [:]
    /// Vault domains the system stopped listing without Desktop or its background agent removing them, by identifier.
    public private(set) var removedOutside: [String: Entry] = [:]

    public init() {}

    public func wasActive(_ id: VaultDomainID) -> Bool { seen[id.identifier]?.wasActive ?? false }

    public func isRemovedOutside(_ id: VaultDomainID) -> Bool { removedOutside[id.identifier] != nil }

    /// The ledger after a successful read of the system's domains at `now`. A vault domain that was listed and no
    /// longer is was removed outside Desktop, unless the background agent recorded removing it after it was last seen
    /// (`agentRemovals`, ``RemovalLog``: that removal has its own explanation). A domain listed again is no longer
    /// "removed outside". Domains Desktop didn't make (no ``VaultDomainID``) are ignored.
    public func reconciled(with current: [DomainSnapshot], agentRemovals: [RemovedDomain] = [],
                           now: Date = .now) -> FinderLinkLedger {
        var next = FinderLinkLedger()
        for domain in current where domain.vault != nil {
            let wasActive = seen[domain.identifier]?.wasActive ?? false
            next.seen[domain.identifier] = Entry(displayName: domain.displayName,
                                                 wasActive: wasActive || domain.state == .active, lastSeen: now)
        }
        let listed = Set(current.map(\.identifier))
        func removedByAgent(_ identifier: String, _ entry: Entry) -> Bool {
            agentRemovals.contains { $0.identifier == identifier && $0.at >= entry.lastSeen }
        }
        for (identifier, entry) in removedOutside where !listed.contains(identifier) && !removedByAgent(identifier, entry) {
            next.removedOutside[identifier] = entry
        }
        for (identifier, entry) in seen where !listed.contains(identifier) && !removedByAgent(identifier, entry) {
            next.removedOutside[identifier] = entry
        }
        return next
    }

    /// Desktop removes the domain itself (Remove from Finder, Add Again, a leftover's Remove): its absence from the
    /// next read isn't news. Also dismisses a "removed outside" note.
    public mutating func forget(_ identifier: String) {
        seen[identifier] = nil
        removedOutside[identifier] = nil
    }

    /// A node was removed from this Mac: its notes go with it.
    public mutating func forget(node: NodeID) {
        let ofNode = { (identifier: String) in VaultDomainID(identifier: identifier)?.nodeID == node }
        removedOutside = removedOutside.filter { !ofNode($0.key) }
    }

    /// Sign-out removes every domain.
    public mutating func forgetAll() {
        self = FinderLinkLedger()
    }
}

/// A vault's place in Finder, decided from the system's domains (``DomainSnapshot``), Desktop's waiting selections
/// (``ConsentGate``) and the ledger. Every surface (the Vaults table and inspector, Files, Settings ▸ Finder) shows this.
public enum FinderLinkStatus: Hashable, Sendable {
    /// Desktop hasn't read the system's domains yet.
    case checking
    /// The last read of the system's domains failed.
    case unreadable
    case notLinked
    /// Selected, and being added now.
    case adding
    /// Selected, and added once Vaulthalla is on under File Providers (the consent gate admits one domain at a time).
    case queued
    case linked
    /// The provider is off in System Settings (no domain of Vaulthalla is allowed). `wasOn`: this vault was in Finder
    /// before, so the switch was turned off rather than never turned on.
    case needsApproval(wasOn: Bool)
    /// Disallowed while another domain is allowed, and never on: stuck behind the consent gate (add it again).
    case stuck
    /// Disallowed while another domain is allowed, after it was on: turned off outside Desktop (add it again).
    case turnedOff
    /// Removed outside Desktop (in Finder, System Settings or by another tool): add it again.
    case removedOutside
    case disconnected
    case hidden

    /// The status of vault `id`.
    public static func resolve(_ id: VaultDomainID, domains: [DomainSnapshot], pending: [VaultDomain],
                               ledger: FinderLinkLedger) -> FinderLinkStatus {
        if let snapshot = domains.first(where: { $0.identifier == id.identifier }) {
            switch snapshot.state {
            case .active: return .linked
            case .disconnected: return .disconnected
            case .hidden: return .hidden
            case .needsUserApproval:
                if ConsentGate.providerEnabled(domains) { return ledger.wasActive(id) ? .turnedOff : .stuck }
                return .needsApproval(wasOn: ledger.wasActive(id))
            }
        }
        if pending.contains(where: { $0.id == id }) {
            return ConsentGate.awaitingApproval(domains) ? .queued : .adding
        }
        return ledger.isRemovedOutside(id) ? .removedOutside : .notLinked
    }

    /// The compact mark the Vaults table shows.
    public enum Mark: Hashable, Sendable {
        case linked
        case notLinked
        case working
        case attention
    }

    public var mark: Mark {
        switch self {
        case .linked: .linked
        case .notLinked: .notLinked
        case .checking, .adding: .working
        case .unreadable, .queued, .needsApproval, .stuck, .turnedOff, .removedOutside, .disconnected, .hidden: .attention
        }
    }

    /// The state in a few words.
    public var title: String {
        switch self {
        case .checking: "Checking Finder…"
        case .unreadable: "Finder status unavailable"
        case .notLinked: "Not in Finder"
        case .adding: "Adding to Finder…"
        case .queued: "Added once Vaulthalla is on in System Settings"
        case .linked: "In Finder"
        case .needsApproval(let wasOn): wasOn ? "Turned off in System Settings" : "Waiting for approval in System Settings"
        case .stuck: "Stuck waiting for approval"
        case .turnedOff: "Turned off outside Vaulthalla"
        case .removedOutside: "Removed outside Vaulthalla"
        case .disconnected: "Disconnected"
        case .hidden: "Hidden"
        }
    }

    /// One or two sentences on what it means and what to do.
    public var detail: String {
        switch self {
        case .checking: "Vaulthalla is reading this vault's Finder status from macOS."
        case .unreadable: "macOS didn't report this vault's Finder status. Try again."
        case .notLinked: "This vault isn't in Finder."
        case .adding: "macOS is adding this vault to Finder."
        case .queued:
            "It's added to Finder once you turn Vaulthalla on under General › Login Items & Extensions › File Providers."
        case .linked: "This vault is in Finder under Locations."
        case .needsApproval(let wasOn):
            wasOn
                ? "Vaulthalla is off under General › Login Items & Extensions › File Providers. Turn it back on to see this vault in Finder."
                : "Turn Vaulthalla on under General › Login Items & Extensions › File Providers in System Settings."
        case .stuck: "macOS left this vault waiting, with nothing in System Settings to approve. Add it again."
        case .turnedOff: "macOS reports this vault turned off for Finder. Add it again to bring it back."
        case .removedOutside: "This vault was removed from Finder outside Vaulthalla. Add it again to bring it back."
        case .disconnected: "macOS reports this vault's Finder location as disconnected."
        case .hidden: "macOS reports this vault's Finder location as hidden."
        }
    }

    /// What the vault's Finder control does first.
    public enum Action: Hashable, Sendable {
        /// Add the vault to Finder (also after it was removed outside Desktop).
        case add
        /// Remove the domain and add it again under the same identifier: it comes up allowed.
        case addAgain
        case openApprovalSettings
        /// Read the system's domains again.
        case checkAgain
        case open
        case none
    }

    public var primaryAction: Action {
        switch self {
        case .notLinked, .removedOutside: .add
        case .stuck, .turnedOff: .addAgain
        case .needsApproval, .queued: .openApprovalSettings
        case .unreadable, .disconnected, .hidden: .checkAgain
        case .linked: .open
        case .checking, .adding: .none
        }
    }

    /// Whether Desktop can take the vault out of Finder: a domain exists, or a selection waits (then it's cancelled).
    public var canRemove: Bool {
        switch self {
        case .linked, .adding, .queued, .needsApproval, .stuck, .turnedOff, .disconnected, .hidden: true
        case .checking, .unreadable, .notLinked, .removedOutside: false
        }
    }
}

/// Changes in a domain that haven't reached the server, as far as the system's pending set tells.
public enum PendingChanges: Hashable, Sendable {
    case none
    /// `count` items; `atLeast` when the system capped the list.
    case some(count: Int, atLeast: Bool)
    /// The system didn't answer in time, or couldn't be asked.
    case unknown
}

/// What Desktop says before taking a vault out of Finder. The removal always keeps changes that haven't uploaded
/// (`NSFileProviderManager.DomainRemovalMode.preserveDirtyUserData`): they're moved to a folder on this Mac rather than
/// deleted, and Desktop shows where (``keptMessage(name:path:)``). Pending changes are warned about by count, so the
/// person can cancel and let them finish.
public struct FinderRemovalNotice: Hashable, Sendable {
    public let title: String
    public let message: String
    public let confirm: String
    /// Changes are waiting or unknown: worth a pause.
    public let warns: Bool

    public static func make(name: String, pending: PendingChanges) -> FinderRemovalNotice {
        let base = "Its files stay on the server, and copies downloaded to this Mac are removed. You can add it to "
            + "Finder again at any time."
        switch pending {
        case .none:
            return FinderRemovalNotice(title: "Remove “\(name)” from Finder?", message: base, confirm: "Remove from Finder",
                                       warns: false)
        case .some(let count, let atLeast):
            let items = atLeast ? "At least \(count) items haven't" : count == 1 ? "1 item hasn't" : "\(count) items haven't"
            return FinderRemovalNotice(
                title: "“\(name)” has changes that haven't uploaded",
                message: "\(items) finished uploading to the server. If you remove the vault now, they won't reach the "
                    + "server: Vaulthalla moves them to a folder on this Mac and shows you where. To upload them, cancel "
                    + "and wait until Finder shows them synced. " + base,
                confirm: "Remove Anyway", warns: true)
        case .unknown:
            return FinderRemovalNotice(
                title: "Remove “\(name)” from Finder?",
                message: "Vaulthalla couldn't check for changes still uploading. Anything that hasn't reached the server "
                    + "is moved to a folder on this Mac, and Vaulthalla shows you where. " + base,
                confirm: "Remove from Finder", warns: true)
        }
    }

    /// After a removal that kept changes aside.
    public static func keptMessage(name: String, path: String) -> String {
        "Changes in “\(name)” that hadn't uploaded were moved to \(path). They are not on the server: copy them back "
            + "into the vault once it's in Finder again, or upload them in Files."
    }
}

/// The result of reading the system's domains (``FinderLinkSync/run(pending:ledger:agentRemovals:admitting:registrar:now:)``).
public struct FinderLinkRead: Hashable, Sendable {
    /// The system's domains; nil when they couldn't be read (the caller keeps what it had and says so).
    public var domains: [DomainSnapshot]?
    /// The waiting selections still without a domain.
    public var pending: [VaultDomain]
    public var ledger: FinderLinkLedger
    /// A failure to read or to add a waiting selection, in words.
    public var problem: String?
}

/// Desktop's reconciliation with the system: read the domains, add the selections the consent gate admits, update the
/// ledger. The app runs it when it becomes active, when a Finder surface appears, when the system posts
/// `NSFileProviderDomainDidChange`, and after each of its own changes; it never trusts an earlier read.
public enum FinderLinkSync {
    /// One reconciliation. `admitting` is false while signing out: nothing is added then. A failed addition doesn't
    /// hide the domains that were read.
    public static func run(pending: [VaultDomain], ledger: FinderLinkLedger, agentRemovals: [RemovedDomain] = [],
                           admitting: Bool = true, registrar: some DomainRegistrar,
                           now: Date = .now) async -> FinderLinkRead {
        var current: [DomainSnapshot]
        do {
            current = try await registrar.domains()
        } catch {
            return FinderLinkRead(domains: nil, pending: pending, ledger: ledger, problem: error.localizedDescription)
        }
        var problem: String?
        // Twice at most: a first domain that starts allowed (the switch was on already) admits the rest at once.
        if admitting {
            for _ in 0..<2 {
                let admitted = ConsentGate.admit(pending, existing: current)
                guard !admitted.isEmpty else { break }
                do {
                    for domain in admitted { try await registrar.add(domain) }
                } catch {
                    problem = error.localizedDescription
                }
                if let read = try? await registrar.domains() { current = read }
                if problem != nil { break }
            }
        }
        let listed = Set(current.map(\.identifier))
        return FinderLinkRead(domains: current, pending: pending.filter { !listed.contains($0.id.identifier) },
                              ledger: ledger.reconciled(with: current, agentRemovals: agentRemovals, now: now),
                              problem: problem)
    }

    /// Desktop's own removal of a domain: forgotten by the ledger first, so the next read doesn't report it removed
    /// outside Desktop, then removed keeping unsynced changes aside. Returns where they went, nil when there were none.
    public static func remove(identifier: String, ledger: inout FinderLinkLedger,
                              registrar: some DomainRegistrar) async throws -> URL? {
        ledger.forget(identifier)
        return try await registrar.removeKeepingUnsyncedChanges(identifier: identifier)
    }
}
