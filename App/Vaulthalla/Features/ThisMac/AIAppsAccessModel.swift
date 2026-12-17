import Foundation
import Observation
import VHCore
import VHVaultAccess

/// Whether an AI app has Vaulthalla's bridge added, as Settings ▸ Agents found it. The app fills it in (this space
/// can't ask the AI apps' tools itself: that spawns processes).
enum AIAppBridge: Hashable, Sendable {
    case added
    case notAdded
    /// Not checked yet, or the check couldn't tell.
    case unknown
}

/// What AI apps may do in the vaults this Mac holds, for the This Mac pages (design/lite-node.md, "Access: one owner"):
/// ``AIAppGrants`` (VHVaultAccess) and what the pages show of it. Behind ``DesktopVaultsFeature`` with the rest of This
/// Mac. The bridge never reads them: the app decides every AI-app request with them (``AIAppsService``).
@MainActor
@Observable
final class AIAppsAccessModel {
    @ObservationIgnored let grants: AIAppGrants
    /// How the app learns whether each AI app has the bridge added (Settings' check, composed by the app).
    @ObservationIgnored var checkBridges: (@MainActor () async -> [AgentClient: AIAppBridge])?
    /// Told after every change: the app tells AI apps' bridges to list their tools again.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?

    private(set) var state: AccessStore.State
    private(set) var roles: [AccessRoleInfo] = []
    /// The permissions an AI app can hold here, in vl-rbac's catalogue order, with its descriptions; empty if the library
    /// couldn't list them (then nothing can be granted).
    private(set) var permissions: [PermissionEntry] = []
    private(set) var bridges: [AgentClient: AIAppBridge] = [:]
    private(set) var checkingBridges = false

    init(grants: AIAppGrants) {
        self.grants = grants
        state = grants.state
        permissions = ((try? AccessPermissions.catalogue()) ?? []).map {
            PermissionEntry(qualified: $0.qualified, description: $0.description, bitPosition: $0.bitPosition, value: false)
        }
        roles = grants.roles()
    }

    /// The AI apps this page lists: every app the bridge knows.
    var apps: [AgentClient] { AgentClient.allCases }
    var basicRoles: [AccessRoleInfo] { roles.filter(\.isBasic) }
    var customRoles: [AccessRoleInfo] { roles.filter { !$0.isBasic } }

    /// Why nothing is allowed (the item is newer, damaged or unreadable); nil when it reads.
    var problem: String? { state.problem }
    var isDamaged: Bool { if case .damaged = state { true } else { false } }

    func reload() {
        grants.reload()
        sync()
    }

    func refreshBridges() async {
        guard let checkBridges, !checkingBridges else { return }
        checkingBridges = true
        bridges = await checkBridges()
        checkingBridges = false
    }

    func grant(_ client: AgentClient, _ uid: String) -> AccessGrant? { state.book?.grant(client, uid) }

    /// How many of `held` (the vaults this Mac holds) an app has access to now (its grants that are on).
    func vaultCount(_ client: AgentClient, held: Set<String>) -> Int {
        (state.book?.grants ?? []).filter { $0.client == client.rawValue && $0.enabled && held.contains($0.vault) }.count
    }

    func role(_ ref: AccessRoleRef) -> AccessRoleInfo? { roles.first { $0.ref == ref } }

    /// "Reader", or the custom role's name; "Unknown role" for one that no longer reads (its grant is refused).
    func roleName(_ ref: AccessRoleRef) -> String { role(ref)?.name ?? "Unknown role" }

    /// How many grants use a role (what an edit changes).
    func uses(_ ref: AccessRoleRef) -> Int { state.book?.grants(using: ref).count ?? 0 }

    /// The vault names of a role's grants, for the delete sheet.
    func grantsUsing(_ ref: AccessRoleRef) -> [AccessGrant] { state.book?.grants(using: ref) ?? [] }

    /// What a grant lets the app do, in plain words: its role's permissions, then each folder rule that is on.
    func summary(_ grant: AccessGrant) -> [String] {
        guard grant.enabled else { return ["Turned off: every request is refused."] }
        guard let role = role(grant.role) else { return ["Its role can't be read, so every request is refused."] }
        let words = AccessWords.summary(role.granted)
        var lines = [words.can]
        if let cannot = words.cannot { lines.append(cannot) }
        for rule in grant.overrides where rule.enabled {
            let what = PermissionCatalog.longLabel(.vault, rule.permission)
            lines.append("\(what) \(rule.effect == .allow ? "allowed" : "denied") in \(rule.glob).")
        }
        return lines
    }

    // MARK: Changes (each returns what went wrong, in words, or nil)

    func setRole(_ ref: AccessRoleRef?, for client: AgentClient, on uid: String) -> String? {
        run { try grants.setRole(ref, for: client, on: uid) }
    }

    func setEnabled(_ on: Bool, for client: AgentClient, on uid: String) -> String? {
        run { try grants.setEnabled(on, for: client, on: uid) }
    }

    func setOverrides(_ overrides: [PathOverride], for client: AgentClient, on uid: String) -> String? {
        run { try grants.setOverrides(overrides, for: client, on: uid) }
    }

    func saveRole(id: UUID?, name: String, description: String, granted: Set<String>) -> Result<UUID, AccessError> {
        do throws(AccessError) {
            let saved = try grants.saveRole(id: id, name: name, description: description, granted: granted)
            sync()
            return .success(saved)
        } catch {
            sync()
            return .failure(error)
        }
    }

    func deleteRole(_ id: UUID, grantsGo: AIAppGrants.Reassignment) -> String? {
        run { try grants.deleteRole(id, grantsGo: grantsGo) }
    }

    func removeVault(_ uid: String) -> String? {
        run { try grants.removeVault(uid) }
    }

    func discardDamaged() -> String? {
        run { try grants.discardDamaged() }
    }

    /// Whether a folder pattern works, by vl-rbac's own check: nil when it does.
    func patternProblem(_ glob: String) -> String? {
        let trimmed = glob.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return Rbac.globProblem(trimmed).map { "That pattern doesn't work: \($0)." }
    }

    private func run(_ change: () throws -> Void) -> String? {
        defer { sync() }
        do {
            try change()
            return nil
        } catch let error as AccessError {
            return error.description
        } catch {
            return "\(error)"
        }
    }

    private func sync() {
        state = grants.state
        roles = grants.roles()
        onChange?()
    }
}
