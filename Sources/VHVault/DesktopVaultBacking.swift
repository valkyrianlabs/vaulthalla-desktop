public import Foundation
public import VHCore
public import VHRecovery
public import VHVaultEngine
public import VHVaultKeys

// This Mac's own vaults take their storage and their recovery through these two protocols (design/lite-node.md, step
// 4): Desktop is a lite server, so neither a backing nor a custodian decides whether this Mac may create, own or
// administer a vault; they only keep its ciphertext, or make its key recoverable without this Mac. Vaulthalla Cloud is
// one implementation of each (``ManagedStorageBacking``, ``AccountKeyCustody``), which the app composes in.

/// Where the ciphertext of a vault this Mac holds is kept, and how this Mac reaches it: this Mac's choice per vault.
/// Vaulthalla Cloud managed storage is one backing (``ManagedStorageBacking``). Each backing hands the engine a
/// ``VaultStore``, so a local directory, the person's own bucket or an opaque backing on a paired server that agrees
/// (desktop#152: a store over the immutable object layout whose bytes the node space only carries) fit the same seam.
public protocol DesktopVaultBacking: Sendable {
    /// Whether a new vault can be placed here now, and if not, where the person goes.
    func readiness() async -> DesktopVaultReadiness

    /// The writer this Mac's engine names in `uid`'s roots. `recorded`: the one this Mac's record of the vault names,
    /// nil for a vault being created.
    func writerID(for uid: String, recorded: String?) async throws(DesktopVaultError) -> String

    /// Makes room for the new vault `uid`, whose key is already recoverable (``DesktopVaultRecoveryCustody``), before
    /// anything is stored.
    func place(_ uid: String, progress: @escaping @Sendable (DesktopVaultCreationStep) -> Void) async throws(DesktopVaultError)

    /// One open vault's way to its storage: the store its engine reads and writes through (`scratch`: this Mac's scratch
    /// folder for the vault), and the link that keeps it reachable while the vault is open.
    func connect(_ uid: String, writer: String, scratch: URL) throws(DesktopVaultError) -> DesktopVaultConnection

    /// The vaults this backing says this Mac holds, whether or not this Mac has their keys (a vault placed here from
    /// another Mac has none yet).
    func placedHere() async throws(DesktopVaultError) -> [String]

    /// This Mac stops holding `uid` here while no session of it is open (an open one lets go through its link).
    func release(_ uid: String) async throws(DesktopVaultError)

    /// Whether nothing of `uid` can have reached this backing: it was never placed here, so this Mac never had a way to
    /// write to it (an unfinished creation may then be discarded, ``DesktopVaults/discardUnfinished(_:)``).
    func neverPlaced(_ uid: String) -> Bool
}

extension DesktopVaultBacking {
    /// Unknown, so never: a backing that can't tell keeps every unfinished creation.
    public func neverPlaced(_ uid: String) -> Bool { false }
}

/// An open vault's store and the link that keeps it reachable (``DesktopVaultBacking/connect(_:writer:scratch:)``).
public struct DesktopVaultConnection: Sendable {
    public var link: any DesktopVaultLink
    public var store: any VaultStore

    public init(link: any DesktopVaultLink, store: any VaultStore) {
        self.link = link
        self.store = store
    }
}

/// What keeps one open vault's storage reachable, beside its engine (for managed storage: ``DeviceAccess``, renewing the
/// bucket key).
public protocol DesktopVaultLink: AnyObject, Sendable {
    /// Keeps the storage reachable until the task is cancelled.
    func run() async
    /// One round of ``run()``: for a session that doesn't run by itself (tests).
    func advance() async
    /// Where the storage stands, as the session reports it.
    func standing() async -> DesktopVaultSession.Standing
    /// The storage refused this Mac's credentials (the File Provider extension saw it): look again now.
    func refused() async
    /// This Mac stops holding the vault: the backing lets go of it. Nothing local is deleted.
    func stopHolding() async throws(DesktopVaultError)
}

/// Who can recover a vault's key without this Mac, and how: the key is made and kept on this Mac, and the custodian
/// gets only what recovers it (an envelope to a recovery key this Mac doesn't hold the secret of in the vault). The
/// account recovery key in Vaulthalla Cloud is one custodian (``AccountKeyCustody``).
public protocol DesktopVaultRecoveryCustody: Sendable {
    /// Whether a new vault can be made recoverable now, and if not, where the person goes.
    func readiness() async -> DesktopVaultReadiness

    /// Wraps version `version` of the new vault `uid`'s key to the custodian: the envelope the vault keeps beside that
    /// key version (in its storage) and that ``record(_:envelopes:versions:keys:writer:)`` gives the custodian.
    func envelope(_ uid: Uid, version: UInt32, key: SecretBytes) async throws(DesktopVaultError) -> Data

    /// Gives the custodian `envelopes` (of `versions`) of `uid`, with this Mac's provenance of each version (its keys
    /// read from `keys`; `writer` is this Mac's origin): from then on the vault is recoverable without this Mac.
    func record(_ uid: String, envelopes: [Data], versions: [UInt32], keys: VaultKeyStore, writer: String)
        async throws(DesktopVaultError)

    /// At each open of a vault this Mac created: records again, with their provenance, the versions the custodian holds
    /// already (a vault recorded before this Mac attested gets them proven; an attested one changes nothing). Best
    /// effort.
    func reattest(_ uid: String, keys: VaultKeyStore, writer: String) async

    /// Every key version of `uid` the custodian can give back to this Mac, with the envelopes they came from (a vault
    /// the person placed here from another Mac).
    func recover(_ uid: String) async throws(DesktopVaultError) -> DesktopVaultRecoveredKeys

    /// Seals `name` for the custodian's view of the account (the portal, the account's other devices) and sends it,
    /// unless it was sent for the current `generation` already. Returns the generation sent, nil when nothing was sent.
    func sendName(_ name: String, of uid: String, sentFor generation: UInt32?) async throws -> UInt32?
}

/// Key versions a custodian gave back (``DesktopVaultRecoveryCustody/recover(_:)``).
public struct DesktopVaultRecoveredKeys: Sendable {
    public var keys: [UInt32: SecretBytes]
    /// The envelope each version came from, as the vault keeps it.
    public var envelopes: [UInt32: Data]

    public init(keys: [UInt32: SecretBytes], envelopes: [UInt32: Data]) {
        self.keys = keys
        self.envelopes = envelopes
    }
}
