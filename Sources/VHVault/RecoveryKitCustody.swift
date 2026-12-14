public import Foundation
public import VHCore
public import VHRecovery
public import VHVaultEngine
public import VHVaultKeys

/// A per-vault recovery kit as the custodian of a vault created with no Vaulthalla Cloud account (the owner's decision of
/// 2026-12-15; design/lite-node.md, step 6). Only existing formats and primitives, as a server makes its kits:
///
/// - a fresh recovery seed per vault (``RecoverySeed/generate()``, vl-keykit `seed.hpp`);
/// - each key version wrapped in KEV1 (``KEV1/wrap(vaultKey:suite:keyVersion:vaultUid:recipientPublicKey:ephemeralSecretForTesting:)``,
///   suite X25519) to the seed's recovery recipient, and kept with the vault's own storage: the engine PUTs it beside the
///   key version (`.vaulthalla/key/<kid>`, an `objects/<kid>` in the immutable layout) before the version is recorded;
/// - the kit written as a `vh.recovery-kit` document (``RecoveryKit/document(seed:vaults:)``), which Desktop and
///   vl-keykit read.
///
/// The kit must be confirmed saved before anything is stored: ``envelope(_:version:key:)``, the first step of a
/// creation, refuses until ``confirm(_:readBack:savedIn:)`` re-read the saved kit and found it opens an envelope of
/// this vault. The seed is held in memory only until the vault is placed and recorded, then forgotten: this Mac keeps no
/// copy. What it keeps until the creation is finished is the envelope (ciphertext wrapped to the kit, in the vault's
/// record, ``DesktopVaultRecord/pendingEnvelope``), never the seed or the kit. Whatever ends the flow (Cancel, another
/// choice of storage, closing the sheet, a creation done) forgets the draft (``discard(_:)``).
/// Recovery (``recover(_:)``) needs nothing of this Mac: the kit the person supplies (``supply(_:from:)``) and the
/// vault's storage, whose envelopes it finds and opens.
public final class RecoveryKitCustody: DesktopVaultRecoveryCustody, @unchecked Sendable {
    /// The store a vault's envelopes are read from while it is recovered (its backing's, with the person's key).
    public typealias Storage = @Sendable (_ uid: String) -> (any VaultStore)?

    let storage: Storage
    private let lock = NSLock()
    /// Seeds of vaults being created, until they are recorded.
    private var drafts: [String: RecoverySeed] = [:]
    /// Drafts whose kit was read back from where the person saved it.
    private var confirmed: [String: DesktopVaultKitPlace] = [:]
    /// Kits the person supplied to recover vaults, until they are used.
    private var supplied: [String: RecoverySeed] = [:]
    /// Where each vault's kit is kept, until its record notes it (``place(of:)``).
    private var places: [String: DesktopVaultKitPlace] = [:]

    public init(storage: @escaping Storage) {
        self.storage = storage
    }

    // MARK: making a kit

    /// A fresh recovery seed for the new vault `uid` and the kit document that holds it, to be saved by the person (a
    /// file, or 1Password). Starting again replaces the draft: a kit saved before no longer counts.
    public func draft(for uid: Uid) -> SecretBytes {
        let seed = RecoverySeed.generate()
        lock.withLock {
            drafts[uid.base32] = seed
            confirmed[uid.base32] = nil
        }
        return RecoveryKit.document(seed: seed, vaults: [RecoveryKit.Entry(uid: uid)])
    }

    /// Confirms the kit saved for `uid`: `readBack` is the kit as it is where the person saved it, read again from there.
    /// It must be a `vh.recovery-kit` naming this vault whose seed opens an envelope wrapped as the vault's will be (a
    /// throwaway key wrapped to the draft's recipient, opened with the read-back seed: KEV1 both ways, nothing kept).
    public func confirm(_ uid: Uid, readBack: SecretBytes, savedIn: DesktopVaultKitPlace) throws(DesktopVaultError) {
        guard let seed = lock.withLock({ drafts[uid.base32] }) else { throw .notReady(.recoveryKitNotSaved) }
        let kit = try Self.parse(readBack)
        guard kit.vault(uid) != nil else { throw .kitUnreadable("it names another vault") }
        let probe = SecretBytes((0 ..< 32).map { _ in UInt8.random(in: .min ... .max) })
        guard let envelope = try? KEV1.wrap(vaultKey: probe, suite: .x25519, keyVersion: 1, vaultUid: uid,
                                            recipientPublicKey: seed.x25519PublicKey()),
              let opened = try? KEV1.unwrap(envelope, recipient: kit.seed.recipient(), vaultUid: uid),
              opened.key.withUnsafeBytes({ a in probe.withUnsafeBytes { b in a.elementsEqual(b) } })
        else { throw .kitUnreadable("its recovery seed isn't this vault's") }
        lock.withLock {
            confirmed[uid.base32] = savedIn
            places[uid.base32] = savedIn
        }
    }

    /// Where the kit of `uid` was confirmed saved, while it is being created.
    public func confirmedPlace(_ uid: String) -> DesktopVaultKitPlace? { lock.withLock { confirmed[uid] } }

    /// Forgets a vault's draft: its seed, its confirmation and where its kit was saved (the flow ended, whichever way).
    public func discard(_ uid: String) {
        lock.withLock {
            drafts[uid] = nil
            confirmed[uid] = nil
            places[uid] = nil
        }
    }

    /// Where the kit of `uid` is kept (the keeping's mark notes it in the vault's record). Kept until the vault is
    /// recorded or the draft discarded, so a creation that is undone and tried again notes it too.
    public func place(of uid: String) -> DesktopVaultKitPlace? { lock.withLock { places[uid] } }

    /// Whether anything of `uid`'s creation or recovery is still in memory (a seed, or where its kit was saved).
    public func holdsAnything(of uid: String) -> Bool {
        lock.withLock { drafts[uid] != nil || confirmed[uid] != nil || supplied[uid] != nil || places[uid] != nil }
    }

    // MARK: recovering with a kit

    /// A kit the person supplies to recover a vault (a file they kept, or read from 1Password): the vaults it names.
    /// Kept in memory until ``recover(_:)`` uses it.
    @discardableResult
    public func supply(_ document: SecretBytes, from place: DesktopVaultKitPlace) throws(DesktopVaultError) -> [String] {
        let kit = try Self.parse(document)
        guard !kit.vaults.isEmpty else { throw .kitUnreadable("it names no vault") }
        let uids = kit.vaults.map(\.uid.base32)
        lock.withLock {
            for uid in uids {
                supplied[uid] = kit.seed
                places[uid] = place
            }
        }
        return uids
    }

    /// Reads a kit document (the copy handed to the reader is wiped after).
    static func parse(_ document: SecretBytes) throws(DesktopVaultError) -> RecoveryKit {
        var data = document.withUnsafeBytes { Data($0) }
        defer { data.resetBytes(in: 0 ..< data.count) }
        do {
            return try RecoveryKit(json: data)
        } catch {
            throw .kitUnreadable("it doesn't read as a recovery kit")
        }
    }

    /// Forgets supplied kits that weren't used (a recovery that failed or was cancelled): no seed stays in memory.
    public func forgetSupplied() {
        lock.withLock {
            for uid in supplied.keys { places[uid] = nil }
            supplied = [:]
        }
    }

    // MARK: DesktopVaultRecoveryCustody

    /// Nothing is needed beforehand: each vault's kit is made and confirmed on its own.
    public func readiness() async -> DesktopVaultReadiness { .ready }

    /// KEV1 to the draft seed's recovery recipient, only once its kit was confirmed saved.
    public func envelope(_ uid: Uid, version: UInt32, key: SecretBytes) async throws(DesktopVaultError) -> Data {
        guard let seed = lock.withLock({ confirmed[uid.base32] != nil ? drafts[uid.base32] : nil }) else {
            throw .notReady(.recoveryKitNotSaved)
        }
        do {
            return try KEV1.wrap(vaultKey: key, suite: .x25519, keyVersion: version, vaultUid: uid,
                                 recipientPublicKey: seed.x25519PublicKey())
        } catch {
            throw .keys("the vault's key couldn't be wrapped to its recovery kit")
        }
    }

    /// The envelopes go into the vault's own storage with the key versions (the engine PUTs them; this Mac's record keeps
    /// the first until it is confirmed there); the custodian is the kit the person holds. Called once the vault is
    /// placed: the seed is forgotten here, this Mac keeps no copy. (The kit was confirmed before the envelope was made.)
    public func record(_ uid: String, envelopes: [Data], versions: [UInt32], keys: VaultKeyStore, writer: String)
        async throws(DesktopVaultError)
    {
        discard(uid)
    }

    /// Nothing to attest to: a kit carries no provenance of this Mac (a server taking such a vault over proves it by
    /// salvage, as for any vault without attestations).
    public func reattest(_ uid: String, keys: VaultKeyStore, writer: String) async {}

    /// Every key version of `uid` whose envelope in the vault's storage opens with the kit the person supplied.
    public func recover(_ uid: String) async throws(DesktopVaultError) -> DesktopVaultRecoveredKeys {
        guard let wire = Uid(base32: uid) else { throw .unknownVault }
        guard let seed = lock.withLock({ supplied[uid] }) else { throw .kitUnreadable("no kit was given for this vault") }
        guard let store = storage(uid) else { throw .unknownVault }
        let found: Result<DesktopVaultRecoveredKeys, DesktopVaultError> = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: Result { () throws(DesktopVaultError) in try Self.open(store, wire, seed) })
            }
        }
        let keys = try found.get()
        lock.withLock { supplied[uid] = nil }
        return keys
    }

    /// Nobody views the vault's name through a kit: nothing is sent.
    public func sendName(_ name: String, of uid: String, sentFor generation: UInt32?) async throws -> UInt32? { nil }

    // MARK: reading the envelopes

    /// The vault's KEV1 envelopes, found in its storage without anything of this Mac: under `.vaulthalla/key/` in the
    /// provider-versioned layout; in the immutable layout among `objects/`, as the objects of an X25519 envelope's size
    /// (150 bytes) whose id is the envelope's own kid (base32 of its SHA-256's first 16 bytes) and whose header names
    /// this vault and the kit's recipient. Each is opened with the kit's seed.
    static func open(_ store: any VaultStore, _ uid: Uid, _ seed: RecoverySeed) throws(DesktopVaultError) -> DesktopVaultRecoveredKeys {
        let size = UInt64(KEV1.fixedPrefixCount + 32 + KEV1.wrappedCount)
        let recipient = KEV1.recipientID(seed.x25519PublicKey())
        let listed: [ListedObject]
        do {
            listed = store.immutableContent ? try store.list(prefix: "objects/").filter { $0.size == size }
                : try store.list(prefix: KEV1.objectPrefix)
        } catch {
            throw .vault(VaultError(local: "store", "The vault's storage couldn't be listed: \(error)"))
        }
        var keys: [UInt32: SecretBytes] = [:], envelopes: [UInt32: Data] = [:]
        for object in listed {
            guard let body = try? store.get(object.key, versionID: nil).bytes,
                  let header = try? KEV1.inspect(body), header.vaultUid == uid, header.recipientID == recipient
            else { continue }
            let named = store.immutableContent ? "objects/" : KEV1.objectPrefix
            guard object.key == named + KEV1.kid(body) else { continue }
            guard let opened = try? KEV1.unwrap(body, recipient: seed.recipient(), vaultUid: uid) else { continue }
            keys[opened.keyVersion] = opened.key
            envelopes[opened.keyVersion] = body
        }
        guard !keys.isEmpty else { throw .kitOpensNoKey }
        return DesktopVaultRecoveredKeys(keys: keys, envelopes: envelopes)
    }
}

// MARK: - where a kit is saved

/// Somewhere other than a file the app can save a vault's recovery kit and read it back, offered when it is available
/// (1Password through the bundled helper). The app composes it in: this Mac's modules link nothing that spawns a process.
public protocol RecoveryKitKeeper: Sendable {
    /// Where it keeps kits, as the vault's record says.
    var place: DesktopVaultKitPlace { get }
    /// Whether it can be offered now (set up on this Mac), without asking the person anything.
    func isAvailable() async -> Bool
    /// Saves `kit` (the document) as its own item for the vault `uid` named `name`, then reads it back from there: the
    /// bytes it holds now, for ``RecoveryKitCustody/confirm(_:readBack:savedIn:)``.
    func save(_ kit: SecretBytes, uid: String, name: String) async throws -> SecretBytes
    /// The kits it holds (no seed), for recovering a vault.
    func kits() async throws -> [RecoveryKitListing]
    /// One kit's document, for ``RecoveryKitCustody/supply(_:from:)``.
    func read(_ kit: RecoveryKitListing) async throws -> SecretBytes
}

/// A kit a ``RecoveryKitKeeper`` holds, without its seed.
public struct RecoveryKitListing: Sendable, Hashable, Identifiable {
    public var id: String
    public var vaultUid: String
    public var vaultName: String
    public var savedAt: String?

    public init(id: String, vaultUid: String, vaultName: String, savedAt: String?) {
        self.id = id
        self.vaultUid = vaultUid
        self.vaultName = vaultName
        self.savedAt = savedAt
    }
}

// MARK: - the keeping

extension DesktopVaultKeeping {
    /// The person's own bucket with a per-vault recovery kit: what this Mac creates with no Vaulthalla Cloud account.
    public static func ownBucket(_ backing: OwnBucketBacking, kits: RecoveryKitCustody) -> DesktopVaultKeeping {
        DesktopVaultKeeping(id: OwnBucketBacking.keepingID, backing: backing, custody: kits, envelopesInStorage: true) { record in
            record.immutableStore = true
            if let place = kits.place(of: record.uid) { record.kitSavedIn = place }
        }
    }
}

// MARK: - where a kit file was saved

/// Whether a kit file the person saved is on this Mac's own disk, where it is lost with this Mac. The app doesn't refuse
/// such a place (a folder iCloud Drive or a backup syncs is on this disk too, and the app can't tell reliably); it says
/// so and asks the person to acknowledge it.
public enum RecoveryKitFileLocation {
    /// What the system says about the volume a file is on.
    public struct Volume: Sendable, Equatable {
        /// The volume's identity (its UUID, `volumeUUIDStringKey`); nil when the system didn't say.
        public var identifier: String?
        public var isInternal: Bool?
        public var isRemovable: Bool?
        public var isEjectable: Bool?
        public var isLocal: Bool?

        public init(identifier: String?, isInternal: Bool?, isRemovable: Bool?, isEjectable: Bool?, isLocal: Bool?) {
            self.identifier = identifier
            self.isInternal = isInternal
            self.isRemovable = isRemovable
            self.isEjectable = isEjectable
            self.isLocal = isLocal
        }

        /// The volume of `url` (a file, or this app's own container for this Mac's startup volume).
        public static func of(_ url: URL) -> Volume {
            let v = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsInternalKey, .volumeIsRemovableKey,
                                                      .volumeIsEjectableKey, .volumeIsLocalKey])
            return Volume(identifier: v?.volumeUUIDString, isInternal: v?.volumeIsInternal,
                          isRemovable: v?.volumeIsRemovable, isEjectable: v?.volumeIsEjectable, isLocal: v?.volumeIsLocal)
        }
    }

    /// Whether a file on `file` is lost with this Mac: the volume this Mac's own data is on (`thisMac`, its startup
    /// volume's data), or another disk built into it. A removable, ejectable or network volume isn't; one the system
    /// says nothing about is, to be safe.
    public static func lostWithThisMac(file: Volume, thisMac: Volume) -> Bool {
        if let a = file.identifier, let b = thisMac.identifier, a == b { return true }
        if file.isRemovable == true || file.isEjectable == true || file.isLocal == false { return false }
        if file.isInternal == true { return true }
        return file.identifier == nil || file.isInternal == nil
    }
}
