public import Foundation
public import VHCloud
public import VHCore
public import VHRecovery
import OSLog

/// Vaulthalla Cloud's account recovery key as one recovery custody of this Mac's vaults (design/lite-node.md, step 4;
/// design/desktop-vaults.md, "Lifecycle" and "Key provenance"): each key version wrapped in KEV1 to the account key's
/// X25519 key and enrolled with this Mac's provenance before anything is stored, so the vault is recoverable without
/// this Mac; the envelopes opened again with the held account key for a vault placed here from another Mac; and the
/// vault's name sealed to the account key for the portal and the account's other devices. The app composes it in;
/// nothing in ``DesktopVaults`` names it.
public struct AccountKeyCustody: DesktopVaultRecoveryCustody {
    let client: CloudClient
    let account: CloudAccount
    /// This Mac's attestation key, in the account's app-only items (never the group shared with the extension).
    let attestationKeys: AttestationKeyStore
    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "vault.desktop")

    /// `items`: the account's app-only items (the attestation key lives there).
    public init(client: CloudClient, account: CloudAccount, items: LeasedAccountItems) {
        self.client = client
        self.account = account
        attestationKeys = AttestationKeyStore(items: items)
    }

    func installationID() throws(DesktopVaultError) -> String {
        guard let link = try? client.link(), link.state == .linked, let id = link.installationID else { throw .notReady(.unlinked) }
        return id
    }

    /// Linked, holding the current account key, and an offline copy of it confirmed (the cloud refuses managed storage
    /// without one, and a vault kept only there couldn't be recovered if this Mac were lost).
    public func readiness() async -> DesktopVaultReadiness {
        guard (try? installationID()) != nil else { return .unlinked }
        do {
            guard try await account.status().holdsCurrent else { return .noAccountKey }
            guard try await client.storage().accountKeyOfflineCopyConfirmed else { return .offlineCopyNeeded }
            return .ready
        } catch {
            let e = DeviceAccessError.from(error)
            return e == .unlinked ? .unlinked : .unavailable(e.message)
        }
    }

    /// KEV1 to the held account key's X25519 key.
    public func envelope(_ uid: Uid, version: UInt32, key: SecretBytes) async throws(DesktopVaultError) -> Data {
        do {
            guard let statement = try await account.heldStatement() else { throw DesktopVaultError.notReady(.noAccountKey) }
            return try KEV1.wrap(vaultKey: key, suite: .x25519, keyVersion: version, vaultUid: uid,
                                 recipientPublicKey: statement.x25519PublicKey)
        } catch {
            throw DesktopVaultError.from(error)
        }
    }

    /// Enrolled (`PUT /v1/recovery/vaults/{uid}`, which registers the vault as this Mac's) with this Mac's provenance of
    /// each version (its key check and attestation), so a server can adopt it.
    public func record(_ uid: String, envelopes: [Data], versions: [UInt32], keys: VaultKeyStore, writer: String)
        async throws(DesktopVaultError)
    {
        do {
            _ = try await client.enrollDesktopVault(uid, envelopes: envelopes, versions: versions,
                                                    provenance: try provenance(uid, versions: versions, keys: keys, writer: writer))
        } catch {
            throw DesktopVaultError.from(error)
        }
    }

    /// The envelopes the cloud has already (the same bytes: nothing new is stored), enrolled again with their
    /// provenance; none, nothing to backfill (the cloud lets the enrolling Mac fill a bare version once).
    public func reattest(_ uid: String, keys: VaultKeyStore, writer: String) async {
        do {
            guard let held = try keys.versions(uid) else { return }
            guard let recorded = try await client.vaultEnvelopes(uid), !recorded.isEmpty else { return }
            let envelopes = recorded.compactMap { Base64URL.decode($0.envelope) }
            let p = try provenance(uid, versions: held.versions, keys: keys, writer: writer)
            _ = try await client.enrollDesktopVault(uid, envelopes: envelopes, versions: held.versions, provenance: p)
        } catch {
            Self.log.notice("provenance: not recorded yet: \(String(describing: error), privacy: .public)")
        }
    }

    /// The cloud's envelopes of `uid`, opened with this Mac's account key (one unlock).
    public func recover(_ uid: String) async throws(DesktopVaultError) -> DesktopVaultRecoveredKeys {
        guard let wire = Uid(base32: uid) else { throw .unknownVault }
        do {
            guard let envelopes = try await client.vaultEnvelopes(uid), !envelopes.isEmpty else { throw DesktopVaultError.noKeyForVault }
            let keys = try await account.openVaultKeys(envelopes, vaultUid: wire)
            guard !keys.isEmpty else { throw DesktopVaultError.noKeyForVault }
            let raw = Dictionary(envelopes.compactMap { e in Base64URL.decode(e.envelope).map { (e.keyVersion, $0) } }) { a, _ in a }
            return DesktopVaultRecoveredKeys(keys: keys, envelopes: raw)
        } catch {
            throw DesktopVaultError.from(error)
        }
    }

    /// The sealed label (`vh.vault-label.v1`) to the current account key generation, sent with
    /// `PUT /v1/vaults/{uid}/label` unless the cloud has it for that generation already, as a server reseals after a
    /// rotation. The cloud stores a ciphertext it can't open: it sees that a label exists, its fixed size (240 bytes: the
    /// name is padded to 128), the generation and account in its clear prefix, and when it changed.
    public func sendName(_ name: String, of uid: String, sentFor generation: UInt32?) async throws -> UInt32? {
        guard let sealed = try await account.sealLabel(name, vaultUid: uid) else { return nil }
        if generation == sealed.generation { return nil }
        try await client.putVaultLabel(uid, sealed: sealed.sealed)
        return sealed.generation
    }

    /// This Mac's provenance of `versions` of `uid` (design/desktop-vaults.md, "Key provenance"): each key from the
    /// keychain, checked and attested with vl-keykit.
    func provenance(_ uid: String, versions: [UInt32], keys: VaultKeyStore, writer: String) throws -> VaultProvenance {
        try attestationKeys.provenance(uid: uid, installationID: writer, versions: versions) { v, use in
            guard try keys.withKey(uid, version: v, { try use($0) }) != nil else {
                throw VaultError(local: "no_vault_key", "This Mac holds no key of this vault.")
            }
        }
    }
}
