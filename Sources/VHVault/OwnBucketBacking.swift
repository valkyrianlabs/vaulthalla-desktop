public import Foundation
public import VHCore
import VHRecovery
public import VHVaultEngine
public import VHVaultKeys

/// The person's own S3 bucket and a key they made for it, as they type them in: where a vault's ciphertext goes when no
/// Vaulthalla Cloud account keeps it. The application key goes straight into zeroing bytes; nothing here prints it.
public struct OwnBucket: Sendable, CustomStringConvertible {
    /// `https://s3.us-west-004.backblazeb2.com` (plain `http` only to a loopback address).
    public var endpoint: String
    public var region: String
    public var bucket: String
    public var keyID: String
    public var secret: SecretBytes

    public init(endpoint: String, region: String, bucket: String, keyID: String, secret: SecretBytes) {
        self.endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        self.region = region.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keyID = keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secret = secret
    }

    public var description: String { "OwnBucket(\(bucket) at \(endpoint), key redacted)" }

    /// What the person typed, checked before anything is sent: the store refuses anything else anyway.
    public func validated() throws(DesktopVaultError) -> OwnBucket {
        guard let url = URLComponents(string: endpoint), let host = url.host, !host.isEmpty,
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(host)),
              url.path.isEmpty || url.path == "/"
        else { throw .invalidKey("storage address (an https:// address, as your provider shows it for S3)") }
        guard !region.isEmpty, region.utf8.count <= 64, region.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw .invalidKey("region")
        }
        let bucketChars = Set("abcdefghijklmnopqrstuvwxyz0123456789-.")
        guard (3 ... 63).contains(bucket.count), bucket.allSatisfy(bucketChars.contains) else { throw .invalidKey("bucket name") }
        try Self.validate(keyID: keyID, secret: secret)
        return self
    }

    /// A key ID and an application key as S3 providers make them (unreserved characters; printable ASCII).
    static func validate(keyID: String, secret: SecretBytes) throws(DesktopVaultError) {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard (1 ... 128).contains(keyID.count), keyID.allSatisfy(unreserved.contains) else { throw .invalidKey("key ID") }
        let printable = secret.withUnsafeBytes { b in (1 ... 256).contains(b.count) && b.allSatisfy { $0 > 0x20 && $0 < 0x7F } }
        guard printable else { throw .invalidKey("application key") }
    }

    /// As this Mac keeps it for `uid`: the way it keeps a vault's own-storage key after an ejection (``BucketKeyStore``,
    /// the keychain group shared with the File Provider extension, `origin` customer, no expiry).
    func key(for uid: String) -> BucketKey {
        BucketKey(vaultUid: uid, keyID: keyID, access: "full", bucket: bucket, bucketID: "", s3Endpoint: endpoint,
                  region: region, expiresAt: BucketKey.noExpiry, renewAfter: BucketKey.noExpiry, secret: secret,
                  origin: .customer)
    }

    /// Lent to a store only to check the bucket, or to read a vault's envelopes while recovering it.
    func credentials() -> any S3CredentialSource { OwnKeyCredentials(key(for: "")) }
}

/// The person's own bucket as one backing of this Mac's vaults (design/lite-node.md, step 6), with no Vaulthalla Cloud
/// account: one vault per bucket, kept as immutable objects (`S3Store`'s `immutableConditional` layout) only after
/// ``S3ProviderCheck`` found the bucket empty and the provider honouring create-only writes, native versions and
/// conditional root writes. The person's key is kept where the app keeps a vault's own-storage key after an ejection
/// (``BucketKeyStore``, `origin` customer), so the File Provider extension signs with it too; a key the provider refuses
/// pauses the vault until they enter another (``useOwnKey(_:keyID:secret:in:)``, checked with reads first). Nothing is
/// renewed and nobody else is asked: the bucket is the person's.
public final class OwnBucketBacking: DesktopVaultBacking, @unchecked Sendable {
    /// The keeping this backing serves, as a vault's record names it.
    public static let keepingID = "own-bucket"

    /// A store over the person's bucket signed with `credentials`, in `persistence`'s layout.
    public typealias StoreFactory = @Sendable (_ credentials: any S3CredentialSource, _ scratch: URL,
                                               _ persistence: S3Store.Persistence) -> S3Store

    let bucketKeys: BucketKeyStore
    let refusals: KeyRefusalSignal
    let makeStore: StoreFactory
    private let lock = NSLock()
    /// Buckets checked for a vault being created, kept here until it is placed (never on disk until then).
    private var checked: [String: OwnBucket] = [:]
    /// Vaults being recovered into a bucket the person named (their key is kept already).
    private var recovering: Set<String> = []

    /// `vaultItems`: the keychain group shared with the File Provider extension (``VaultItems/app(lease:)`` in the app);
    /// `container`: the app group container (the extension's refusal signal).
    public init(vaultItems: VaultItems, container: URL, makeStore: StoreFactory? = nil) {
        bucketKeys = BucketKeyStore(vaultItems: vaultItems)
        refusals = KeyRefusalSignal(container: container)
        self.makeStore = makeStore ?? { c, scratch, p in S3Store(credentials: c, scratch: scratch, persistence: p) }
    }

    /// The bucket that keeps `uid` (from this Mac's keychain item; no secret).
    public func location(_ uid: String) -> BucketLocation? { try? bucketKeys.location(uid) }

    /// Whether the provider refused the key kept for `uid` (the vault waits for another of the person's).
    public func keyWasRefused(_ uid: String) -> Bool { (try? bucketKeys.ownKeyWasRefused(uid)) == true }

    // MARK: before a vault is placed

    /// Checks `bucket` for the new vault `uid` (``S3ProviderCheck``: empty, create-only writes, versions, conditional
    /// roots; a few requests under `.vaulthalla/probe/`, deleted after) and keeps it, in memory only, until
    /// ``place(_:progress:)``. Nothing of the vault is written.
    public func check(_ bucket: OwnBucket, for uid: String, scratch: URL) async throws(DesktopVaultError) {
        let bucket = try bucket.validated()
        let store = makeStore(bucket.credentials(), scratch, .providerVersions)
        let refusal: S3ProviderCheck.Refusal? = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(S3ProviderCheck.Refusal) {
                    try S3ProviderCheck.check(store)
                    done.resume(returning: nil)
                } catch {
                    done.resume(returning: error)
                }
            }
        }
        if let refusal { throw .bucket(refusal) }
        lock.withLock { checked[uid] = bucket }
    }

    /// Forgets a checked bucket (and the key typed for it) of a vault whose creation flow ended without placing it.
    public func forget(_ uid: String) { _ = lock.withLock { checked.removeValue(forKey: uid) } }

    /// Whether a checked bucket of `uid` (with the key typed for it) is still in memory.
    public func holdsChecked(_ uid: String) -> Bool { lock.withLock { checked[uid] != nil } }

    /// Keeps the person's key for `uid`, a vault they are recovering from `bucket` with its kit (``DesktopVaults/adopt``):
    /// the store reads its envelopes with it, and the vault syncs with it once recovered.
    public func keepForRecovery(_ bucket: OwnBucket, uid: String) throws(DesktopVaultError) {
        let bucket = try bucket.validated()
        do {
            try bucketKeys.save(bucket.key(for: uid))
        } catch {
            throw DesktopVaultError.from(error)
        }
        lock.withLock { _ = recovering.insert(uid) }
    }

    /// A recovery that didn't finish: its key is forgotten again.
    public func abandonRecovery(_ uid: String) {
        let was = lock.withLock { recovering.remove(uid) != nil }
        if was { try? bucketKeys.delete(uid) }
    }

    /// The store a vault's custodian reads its envelopes from while recovering it (the key kept for it).
    public func recoveryStore(_ uid: String, scratch: URL) -> any VaultStore {
        makeStore(SharedBucketKeyCredentials(store: bucketKeys, uid: uid, signal: refusals), scratch, .immutableConditional)
    }

    // MARK: DesktopVaultBacking

    /// Nothing to link: each vault's bucket is checked on its own (``check(_:for:scratch:)``).
    public func readiness() async -> DesktopVaultReadiness { .ready }

    /// The writer this Mac's engine names: the one recorded, else a fresh id for this vault on this Mac (no cloud
    /// installation to borrow one from; one Mac writes a vault).
    public func writerID(for uid: String, recorded: String?) async throws(DesktopVaultError) -> String {
        recorded ?? "mac-" + Uid.random().base32
    }

    /// The checked bucket's key, kept for the vault from now on.
    public func place(_ uid: String, progress: @escaping @Sendable (DesktopVaultCreationStep) -> Void) async throws(DesktopVaultError) {
        guard let bucket = lock.withLock({ checked[uid] }) else { throw .notReady(.storageNotChecked) }
        progress(.registering)
        do {
            try bucketKeys.save(bucket.key(for: uid))
        } catch {
            throw DesktopVaultError.from(error)
        }
        lock.withLock { _ = checked.removeValue(forKey: uid) }
    }

    public func connect(_ uid: String, writer: String, scratch: URL) throws(DesktopVaultError) -> DesktopVaultConnection {
        let credentials = SharedBucketKeyCredentials(store: bucketKeys, uid: uid, signal: refusals)
        lock.withLock { _ = recovering.remove(uid) }
        return DesktopVaultConnection(link: OwnBucketLink(uid: uid, bucketKeys: bucketKeys),
                                      store: makeStore(credentials, scratch, .immutableConditional))
    }

    /// Only a vault being recovered into a bucket the person named: nobody else places a vault on this Mac.
    public func placedHere() async throws(DesktopVaultError) -> [String] { lock.withLock { Array(recovering) } }

    /// Nothing to tell anyone: the bucket is the person's. Its key stays (as a vault's keys stay).
    public func release(_ uid: String) async throws(DesktopVaultError) {}

    /// No key of the person's was ever kept for `uid` (not even a refused one's tombstone): this Mac never had a way to
    /// write to its bucket. A keychain that can't be read says nothing, so never.
    public func neverPlaced(_ uid: String) -> Bool {
        do { return try bucketKeys.location(uid) == nil } catch { return false }
    }

    // MARK: another key

    /// The person's new key for the bucket of `uid` (the provider refused the old one, or they replace it): checked with
    /// reads only first (the vault's current root, fetched with it, must open with the vault's keys and follow what this
    /// Mac knows: ``VaultBucketCheck``), then kept where the old one was. The key is never logged.
    public func useOwnKey(_ uid: String, keyID: String, secret: SecretBytes, in vaults: DesktopVaults)
        async throws(DesktopVaultError)
    {
        guard let session = await vaults.session(uid), let wire = Uid(base32: uid), let location = location(uid) else {
            throw .unknownVault
        }
        let id = keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        try OwnBucket.validate(keyID: id, secret: secret)
        let own = BucketKey(vaultUid: uid, keyID: id, access: "full", bucket: location.bucket, bucketID: location.bucketID,
                            s3Endpoint: location.s3Endpoint, region: location.region, expiresAt: BucketKey.noExpiry,
                            renewAfter: BucketKey.noExpiry, secret: secret, origin: .customer)
        let credentials = OwnKeyCredentials(own)
        let probe = makeStore(credentials, vaults.registry.scratchURL(uid), .immutableConditional)
        let keys = KeychainVaultKeys(store: vaults.vaultKeys, uid: uid)
        let known = await session.knownHead()
        let checked: VaultBucketCheck.Refusal? = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(VaultBucketCheck.Refusal) {
                    _ = try VaultBucketCheck.verify(probe, uid: wire, keys: keys, known: known)
                    done.resume(returning: nil)
                } catch {
                    done.resume(returning: error)
                }
            }
        }
        if let checked { throw .ownKey(credentials.wasRefused ? .keyRefused : checked) }
        do {
            try bucketKeys.save(own)
        } catch {
            throw DesktopVaultError.from(error)
        }
        await session.ownKeyInUse()
    }
}

/// A vault in the person's own bucket stays reachable while the key kept for it isn't refused; nothing renews it.
final class OwnBucketLink: DesktopVaultLink, @unchecked Sendable {
    let uid: String
    let bucketKeys: BucketKeyStore

    init(uid: String, bucketKeys: BucketKeyStore) {
        self.uid = uid
        self.bucketKeys = bucketKeys
    }

    func run() async {}
    func advance() async {}

    func standing() async -> DesktopVaultSession.Standing {
        // No key kept (refused, or never kept on this Mac): the vault waits for one of the person's.
        (try? bucketKeys.load(uid)) != nil ? .init(reach: .inForce) : .init(reach: .needsOwnKey(.refused))
    }

    /// The provider refused the key (a 401 or 403, seen here or by the File Provider extension): it is dropped, with a
    /// tombstone that says the vault waits for another of the person's keys.
    func refused() async {
        try? bucketKeys.delete(uid, revokedReason: BucketKeyStore.ownKeyRefused)
    }

    func stopHolding() async throws(DesktopVaultError) {}
}

/// The secrets a creation in the person's own bucket holds in memory while its sheet is open: the kit's seed (in
/// ``RecoveryKitCustody``) and the bucket's key as typed (in ``OwnBucketBacking``). Every way out of the flow ends it
/// (``end(_:)``: Cancel, choosing another storage, closing the sheet), and so does a creation that succeeded; a creation
/// in flight when the flow ends forgets them as soon as it returns, so it never loses what it is using.
public final class OwnBucketCreationFlow: @unchecked Sendable {
    let kits: RecoveryKitCustody
    let backing: OwnBucketBacking
    private let lock = NSLock()
    private var creating: Set<String> = []
    private var ended: Set<String> = []

    public init(kits: RecoveryKitCustody, backing: OwnBucketBacking) {
        self.kits = kits
        self.backing = backing
    }

    /// A creation of `uid` starts (Create Vault).
    public func creationStarted(_ uid: String) { _ = lock.withLock { creating.insert(uid) } }

    /// The creation of `uid` returned: when it created the vault, or the flow ended meanwhile, nothing stays in memory;
    /// otherwise the seed and the checked bucket stay, so Create can be tried again with the same kit.
    public func creationEnded(_ uid: String, created: Bool) {
        let forget = lock.withLock { () -> Bool in
            creating.remove(uid)
            return ended.remove(uid) != nil || created
        }
        if forget { wipe(uid) }
    }

    /// The flow of `uid` ended, whichever way: its secrets are forgotten now, or when a creation in flight returns.
    public func end(_ uid: String) {
        let now = lock.withLock { () -> Bool in
            guard creating.contains(uid) else { return true }
            ended.insert(uid)
            return false
        }
        if now { wipe(uid) }
    }

    private func wipe(_ uid: String) {
        kits.discard(uid)
        backing.forget(uid)
    }
}
