public import VHCore

// Recovery kits (`kit.save`, `kits.list`, `kit.reveal`): the `vh.recovery-kit` document of a vault This Mac holds with
// no Vaulthalla Cloud account, kept in 1Password as its own Secure Note. Nothing about it is a key backup
// (`vaulthalla-key-backup/1`); the helper lays it out (Helpers/vaulthalla-1password/README.md, "Recovery kits").

/// What `kit.save` did: the item holding the kit, read back by the helper and compared byte for byte before it answered.
public struct OnePasswordKitSaved: Sendable, Equatable, Decodable {
    public let itemID: String
    public let onePasswordVaultID: String
    /// False when 1Password held this very kit already (nothing was written).
    public let written: Bool
    public let savedAt: String?

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case onePasswordVaultID = "vault_id"
        case written
        case savedAt = "saved_at"
    }
}

/// A kit 1Password holds (`kits.list`): never its seed.
public struct OnePasswordKit: Sendable, Equatable, Hashable, Identifiable, Decodable {
    public let id: String
    public let onePasswordVaultID: String
    public let title: String
    public let vaultUid: String
    public let vaultName: String
    public let savedAt: String?

    enum CodingKeys: String, CodingKey {
        case id = "item_id"
        case onePasswordVaultID = "vault_id"
        case title
        case vaultUid = "vault_uid"
        case vaultName = "vault_name"
        case savedAt = "saved_at"
    }
}

struct WireKits: Decodable { let kits: [OnePasswordKit] }

struct WireKitReveal: Decodable {
    let itemID: String
    let vaultUid: String

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case vaultUid = "vault_uid"
    }
}
