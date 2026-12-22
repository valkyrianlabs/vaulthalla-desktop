public import Foundation
public import VHCore
import Synchronization

/// What AI apps may do in the vaults this Mac holds (design/lite-node.md, "Access: one owner"). The owner (the macOS
/// user) is never evaluated: everything the app and Finder do for them is theirs. An AI app (``AgentClient``) has at most
/// one grant per vault: a basic or custom role plus path overrides, optionally off. No grant, an unreadable store, an
/// unknown role or any failure: refused.
///
/// Every decision is vl-rbac's (`vl_rbac_decide` with only `own` set) on the grant's role rebuilt from the permissions
/// this Mac offers (``AccessPermissions``) with the grant's overrides; nothing here matches a path or a permission itself.
///
/// The one question the bridge asks (part B of step 7): ``decide(_:_:in:path:exists:isDirectory:)``, and
/// ``visible(_:in:directory:entries:)`` to leave out what an app may not see. Safe from any thread; edits write the
/// keychain item and only then change what decisions see.
public final class AIAppGrants: Sendable {
    public let store: AccessStore
    private let now: @Sendable () -> Date
    private let current: Mutex<Loaded>

    struct Loaded: Sendable {
        var state: AccessStore.State
        var bytes: Data?
        let roles = DecidingRoles()
    }

    /// The grants' roles as decisions read them, each made once from the book they came with (a search asks about every
    /// entry it passes). A changed book comes with none, so no decision is ever made on an old one.
    final class DecidingRoles: Sendable {
        struct Key: Hashable { var client: String, vault: String }
        private let made = Mutex<[Key: Result<RbacRole, Refusal>]>([:])

        func role(_ key: Key, _ make: () -> Result<RbacRole, Refusal>) -> Result<RbacRole, Refusal> {
            if let known = made.withLock({ $0[key] }) { return known }
            let role = make()
            made.withLock { $0[key] = role }
            return role
        }
    }

    public init(store: AccessStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
        let (state, bytes) = store.load()
        current = Mutex(Loaded(state: state, bytes: bytes))
    }

    /// What the keychain item said when last read or written.
    public var state: AccessStore.State { current.withLock { $0.state } }

    /// Reads the keychain item again.
    @discardableResult
    public func reload() -> AccessStore.State {
        let (state, bytes) = store.load()
        current.withLock { $0 = Loaded(state: state, bytes: bytes) }
        return state
    }

    // MARK: Roles

    /// Basic roles (the presets offered here) and the owner's custom roles, basic first.
    public func roles() -> [AccessRoleInfo] {
        var out: [AccessRoleInfo] = (try? BasicRoles.offered())?.map {
            AccessRoleInfo(ref: $0.ref, name: $0.label, description: "", granted: $0.granted, isBasic: true)
        } ?? []
        for role in (state.book?.roles ?? []).sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            guard let granted = try? AccessPermissions.granted(by: RbacRole.from(json: role.rbac)) else { continue }
            out.append(AccessRoleInfo(ref: role.ref, name: role.name, description: role.description, granted: granted,
                                      isBasic: false))
        }
        return out
    }

    /// One role as offered here, or nil when it doesn't exist or doesn't read.
    public func role(_ ref: AccessRoleRef) -> AccessRoleInfo? {
        guard let book = state.book, let role = try? resolve(ref, in: book) else { return nil }
        let granted = (try? AccessPermissions.granted(by: role)) ?? []
        switch ref {
        case .basic(let name):
            return AccessRoleInfo(ref: ref, name: AccessWords.roleLabel(name), description: "", granted: granted, isBasic: true)
        case .custom(let id):
            let custom = book.role(id)
            return AccessRoleInfo(ref: ref, name: custom?.name ?? "", description: custom?.description ?? "",
                                  granted: granted, isBasic: false)
        }
    }

    /// Saves a custom role: a new one when `id` is nil, else changes that one, and with it every grant that uses it.
    /// Only offered permissions are kept. Returns its id.
    @discardableResult
    public func saveRole(id: UUID?, name: String, description: String, granted: Set<String>) throws(AccessError) -> UUID {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .nameNeeded }
        if let stray = granted.first(where: { !AccessPermissions.isOffered($0) }) { throw .notOffered(stray) }
        let basicNames = Set(BasicRoles.presetNames.map { AccessWords.roleLabel($0).lowercased() })
        let json: String
        do { json = try AccessPermissions.roleJSON(granting: granted, name: name, description: description) }
        catch { throw .library(error.description) }
        let stamp = now()
        var saved = id ?? UUID()
        try edit { (book: inout AccessBook) throws(AccessError) in
            let clash = book.roles.contains { $0.id != id && $0.name.lowercased() == name.lowercased() }
            if clash || basicNames.contains(name.lowercased()) { throw .nameTaken(name) }
            if let id {
                guard let index = book.roles.firstIndex(where: { $0.id == id }) else { throw .noSuchRole }
                book.roles[index].name = name
                book.roles[index].description = description
                book.roles[index].rbac = json
                book.roles[index].updated = stamp
                saved = id
            } else {
                book.roles.append(CustomRole(id: saved, name: name, description: description, rbac: json, created: stamp,
                                             updated: stamp))
            }
        }
        return saved
    }

    /// Where the grants of a role being deleted go.
    public enum Reassignment: Hashable, Sendable {
        /// Delete only if nothing uses it.
        case refuseIfUsed
        /// They take this role (the owner's explicit choice).
        case to(AccessRoleRef)
        /// Those apps lose their access to those vaults.
        case removeAccess
    }

    /// Deletes a custom role. One in use is refused unless the owner said where its grants go: never a silent wider role.
    public func deleteRole(_ id: UUID, grantsGo reassignment: Reassignment = .refuseIfUsed) throws(AccessError) {
        try edit { (book: inout AccessBook) throws(AccessError) in
            guard book.role(id) != nil else { throw .noSuchRole }
            let ref = AccessRoleRef.custom(id)
            let users = book.grants(using: ref).count
            switch reassignment {
            case .refuseIfUsed:
                if users > 0 { throw .roleInUse(count: users) }
            case .to(let other):
                guard other != ref, (try? resolve(other, in: book)) != nil else { throw .noSuchRole }
                for i in book.grants.indices where book.grants[i].role == ref { book.grants[i].role = other }
            case .removeAccess:
                book.grants.removeAll { $0.role == ref }
            }
            book.roles.removeAll { $0.id == id }
        }
    }

    // MARK: Grants

    public func grant(_ client: AgentClient, _ vault: String) -> AccessGrant? { state.book?.grant(client, vault) }

    /// Gives `client` access to `vault` with `role` (Reader unless the owner picked another), or changes its role;
    /// nil removes its access. Overrides and the on/off switch of an existing grant stay.
    public func setRole(_ role: AccessRoleRef?, for client: AgentClient, on vault: String) throws(AccessError) {
        try edit { (book: inout AccessBook) throws(AccessError) in
            let index = book.grants.firstIndex { $0.client == client.rawValue && $0.vault == vault }
            guard let role else {
                if let index { book.grants.remove(at: index) }
                return
            }
            guard (try? resolve(role, in: book)) != nil else { throw .noSuchRole }
            if let index {
                book.grants[index].role = role
            } else {
                book.grants.append(AccessGrant(client: client, vault: vault, role: role))
            }
        }
    }

    /// Turns a grant on or off without forgetting it.
    public func setEnabled(_ enabled: Bool, for client: AgentClient, on vault: String) throws(AccessError) {
        try edit { (book: inout AccessBook) throws(AccessError) in
            guard let index = book.grants.firstIndex(where: { $0.client == client.rawValue && $0.vault == vault }) else { return }
            book.grants[index].enabled = enabled
        }
    }

    /// Replaces a grant's path overrides; each is checked by the library first (an offered, overridable permission and a
    /// valid glob).
    public func setOverrides(_ overrides: [PathOverride], for client: AgentClient, on vault: String) throws(AccessError) {
        let probe: RbacRole
        do { probe = try RbacRole.empty(name: "", description: "") } catch { throw .library(error.description) }
        var seen: Set<String> = []
        for o in overrides {
            guard AccessPermissions.isOffered(o.permission) else { throw .notOffered(o.permission) }
            if let problem = Rbac.globProblem(o.glob) { throw .invalidGlob(problem) }
            guard seen.insert(o.id).inserted else { throw .library("one folder rule appears twice") }
            do { try probe.setOverride(o.permission, glob: o.glob, allow: o.effect == .allow, enabled: o.enabled) }
            catch { throw .library(error.message ?? error.description) }
        }
        try edit { (book: inout AccessBook) throws(AccessError) in
            guard let index = book.grants.firstIndex(where: { $0.client == client.rawValue && $0.vault == vault }) else { return }
            book.grants[index].overrides = overrides
        }
    }

    /// Forgets every grant on a vault this Mac no longer holds.
    public func removeVault(_ vault: String) throws(AccessError) {
        guard state.book?.grants.contains(where: { $0.vault == vault }) == true else { return }
        try edit { (book: inout AccessBook) throws(AccessError) in book.grants.removeAll { $0.vault == vault } }
    }

    /// Starts over from nothing after the owner chose to, only when the item is damaged (a newer version's waits for an
    /// update instead).
    public func discardDamaged() throws(AccessError) {
        let bytes = current.withLock { $0.bytes }
        try store.discardDamaged(expecting: bytes)
        reload()
    }

    /// Reads the item, applies `change` to its book and writes it back only if the item is as read and decides.
    private func edit(_ change: (inout AccessBook) throws(AccessError) -> Void) throws(AccessError) {
        let (state, bytes) = store.load()
        current.withLock { $0 = Loaded(state: state, bytes: bytes) }
        guard var book = state.book else { throw .storeRefused(state.problem ?? "") }
        try change(&book)
        try store.save(book, expecting: bytes)
        reload()
    }

    // MARK: Decisions

    /// May `client` do `action` on `path` (vault-absolute, "/docs/a.txt") in vault `vault`? `exists`: whether the target
    /// exists; `isDirectory`: whether it is a folder (for a missing target, nil lets the library say what it would be).
    public func decide(_ client: AgentClient, _ action: VaultAction, in vault: String, path: String, exists: Bool,
                       isDirectory: Bool?) -> AccessDecision {
        let app = client.displayName
        let (state, roles) = current.withLock { ($0.state, $0.roles) }
        guard let book = state.book else { return .refused(state.problem ?? "AI app access can't be read.") }
        guard let grant = book.grant(client, vault) else { return .refused("\(app) has no access to this vault.") }
        guard grant.enabled else { return .refused("\(app)'s access to this vault is turned off.") }
        let rbacRole: RbacRole
        do {
            rbacRole = try role(grant, in: book, roles).get()
        } catch {
            return .refused(error.reason)
        }
        let isDir = isDirectory ?? (exists ? false : action.missingTargetIsFolder)
        let decision: RbacDecision
        do {
            decision = try rbacRole.decide(action, path: path, exists: exists, isDirectory: isDir)
        } catch {
            return .refused("\(app)'s request couldn't be checked (\(error.name)), so it was refused.")
        }
        let roleName = switch grant.role {
        case .basic(let name): AccessWords.roleLabel(name)
        case .custom(let id): book.role(id)?.name ?? "its role"
        }
        if decision.allowed {
            if let glob = decision.matchedOverride {
                return .allowed("Allowed by the folder rule for \(glob).", override: glob)
            }
            return .allowed("Allowed by \(app)'s role, \(roleName).", override: nil)
        }
        if decision.missingTarget { return .refused("Nothing is at \(path).") }
        if decision.wrongKind {
            return .refused("\(app) can't \(action.phrase) on a \(isDir ? "folder" : "file").")
        }
        if let glob = decision.matchedOverride {
            return .refused("A folder rule for \(glob) doesn't let \(app) \(action.phrase) there.", override: glob)
        }
        return .refused("\(app)'s role on this vault, \(roleName), doesn't let it \(action.phrase).")
    }

    /// Whether a folder rule of `client`'s grant on `vault` may match `path` or anything below it; false only when
    /// everything there is decided by its kind alone (vl-rbac's `vl_rbac_overrides_may_affect_listing` on the role
    /// ``decide(_:_:in:path:exists:isDirectory:)`` decides on). True whenever that can't be told.
    public func rulesMayReach(_ client: AgentClient, in vault: String, path: String) -> Bool {
        let (state, roles) = current.withLock { ($0.state, $0.roles) }
        guard let book = state.book, let grant = book.grant(client, vault), grant.enabled,
              let role = try? role(grant, in: book, roles).get()
        else { return true }
        return (try? role.overridesMayAffect(path)) ?? true
    }

    /// The entries of `directory` that `client` may see, when it may list the folder at all: the library's Lookup on each
    /// (an entry hidden by a folder rule is left out). A refusal to list says why.
    public func visible<Entry>(_ client: AgentClient, in vault: String, directory: String, entries: [Entry],
                               path: (Entry) -> String, isDirectory: (Entry) -> Bool) -> Listing<Entry> {
        let list = decide(client, .list, in: vault, path: directory, exists: true, isDirectory: true)
        guard list.allowed else { return Listing(entries: [], refusal: list.reason) }
        let shown = entries.filter {
            decide(client, .lookup, in: vault, path: path($0), exists: true, isDirectory: isDirectory($0)).allowed
        }
        return Listing(entries: shown, refusal: nil)
    }

    public struct Listing<Entry> {
        public var entries: [Entry]
        /// Why the folder can't be listed at all; nil when it can.
        public var refusal: String?
    }

    struct Refusal: Error { var reason: String }

    /// ``roleForDecision(_:in:)``, made once per loaded book (`roles` is the one `book` came with).
    private func role(_ grant: AccessGrant, in book: AccessBook, _ roles: DecidingRoles) -> Result<RbacRole, Refusal> {
        roles.role(DecidingRoles.Key(client: grant.client, vault: grant.vault)) {
            do throws(Refusal) { return .success(try roleForDecision(grant, in: book)) } catch { return .failure(error) }
        }
    }

    /// The grant's role from the offered permissions alone, with the grant's overrides.
    func roleForDecision(_ grant: AccessGrant, in book: AccessBook) throws(Refusal) -> RbacRole {
        let app = grant.agent?.displayName ?? grant.client
        let base: RbacRole
        do {
            base = try resolve(grant.role, in: book)
        } catch {
            switch grant.role {
            case .custom(let id) where book.role(id) == nil:
                throw Refusal(reason: "\(app)'s role on this vault no longer exists, so its requests are refused.")
            default:
                throw Refusal(reason: "\(app)'s role on this vault can't be read (\(error.name)), so its requests are refused.")
            }
        }
        do throws(RbacError) {
            let role = try AccessPermissions.stripped(base)
            for o in grant.overrides {
                guard AccessPermissions.isOffered(o.permission) else {
                    throw RbacError(status: RbacError.notOverridable, message: o.permission)
                }
                try role.setOverride(o.permission, glob: o.glob, allow: o.effect == .allow, enabled: o.enabled)
            }
            return role
        } catch {
            throw Refusal(reason: "\(app)'s folder rules on this vault can't be read (\(error.name)), so its requests are refused.")
        }
    }

    /// The role a reference names, as the library holds it (not stripped yet).
    func resolve(_ ref: AccessRoleRef, in book: AccessBook) throws(RbacError) -> RbacRole {
        switch ref {
        case .basic(let name):
            guard BasicRoles.presetNames.contains(name) else { throw RbacError(status: RbacError.notFound, message: name) }
            return try RbacRole.preset(name)
        case .custom(let id):
            guard let custom = book.role(id) else { throw RbacError(status: RbacError.notFound, message: id.uuidString) }
            return try RbacRole.from(json: custom.rbac)
        }
    }
}

/// The answer to "may this app do this here?", with the reason in words.
public struct AccessDecision: Hashable, Sendable {
    public var allowed: Bool
    public var reason: String
    /// The glob of the path override that decided, if one did.
    public var override: String?

    static func allowed(_ reason: String, override: String?) -> AccessDecision {
        AccessDecision(allowed: true, reason: reason, override: override)
    }

    static func refused(_ reason: String, override: String? = nil) -> AccessDecision {
        AccessDecision(allowed: false, reason: reason, override: override)
    }
}
