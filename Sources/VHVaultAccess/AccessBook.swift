public import Foundation
public import VHCore

/// A path override on a grant: one file or folder permission allowed or denied where `glob` matches, whatever the role
/// says (vl-rbac's overrides, as a vault assignment on a server carries them). A disabled one is kept but never applies.
public struct PathOverride: Hashable, Sendable, Codable, Identifiable {
    public enum Effect: String, Hashable, Sendable, Codable, CaseIterable { case allow, deny }

    /// An offered permission ("vault.fs.files.download").
    public var permission: String
    /// A vault-absolute glob ("/private/**"), checked by the library.
    public var glob: String
    public var effect: Effect
    public var enabled: Bool

    public init(permission: String, glob: String, effect: Effect, enabled: Bool = true) {
        self.permission = permission
        self.glob = glob
        self.effect = effect
        self.enabled = enabled
    }

    /// One override per permission and glob, as the library keeps them.
    public var id: String { "\(permission) \(glob)" }
}

/// What one AI app may do in one vault this Mac holds: one role, its path overrides, and whether it is on.
public struct AccessGrant: Hashable, Sendable, Codable {
    /// `AgentClient.rawValue`; kept as text so a client this version doesn't know still reads (and is never matched).
    public var client: String
    /// The vault's uid.
    public var vault: String
    public var role: AccessRoleRef
    public var overrides: [PathOverride]
    /// Off: kept, and every request refused.
    public var enabled: Bool

    public init(client: AgentClient, vault: String, role: AccessRoleRef = .default, overrides: [PathOverride] = [],
                enabled: Bool = true) {
        self.client = client.rawValue
        self.vault = vault
        self.role = role
        self.overrides = overrides
        self.enabled = enabled
    }

    public var agent: AgentClient? { AgentClient(rawValue: client) }
}

/// Everything this Mac keeps about AI apps' access: the owner's custom roles and every grant. A value; ``AIAppGrants``
/// reads and writes it in the keychain.
public struct AccessBook: Hashable, Sendable, Codable {
    public var roles: [CustomRole]
    public var grants: [AccessGrant]

    public init(roles: [CustomRole] = [], grants: [AccessGrant] = []) {
        self.roles = roles
        self.grants = grants
    }

    public func grant(_ client: AgentClient, _ vault: String) -> AccessGrant? {
        grants.first { $0.client == client.rawValue && $0.vault == vault }
    }

    public func role(_ id: UUID) -> CustomRole? { roles.first { $0.id == id } }

    /// The grants that use a role (to say how many an edit changes).
    public func grants(using ref: AccessRoleRef) -> [AccessGrant] { grants.filter { $0.role == ref } }

    /// What makes a stored book ambiguous, in words; nil when it is sound. A book with a problem decides nothing.
    func problem() -> String? {
        var seen: Set<String> = []
        for grant in grants where !seen.insert("\(grant.client)\u{0}\(grant.vault)").inserted {
            return "it holds two grants for one app on one vault"
        }
        if Set(roles.map(\.id)).count != roles.count { return "it holds two custom roles with one id" }
        for grant in grants {
            var keys: Set<String> = []
            for o in grant.overrides where !keys.insert(o.id).inserted {
                return "a grant holds one folder rule twice"
            }
        }
        return nil
    }
}
