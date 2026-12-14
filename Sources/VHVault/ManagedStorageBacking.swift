public import Foundation
public import VHCloud
public import VHCore
import VHRecovery

/// Vaulthalla Cloud's managed storage as one backing of this Mac's vaults (design/lite-node.md, step 4; the lifecycle in
/// design/desktop-vaults.md): the vault registered with the account and its storage switched on; per open vault a
/// ``DeviceAccess`` that renews its short-lived bucket key, signing the S3 store's requests; the vaults the account
/// holder placed on this Mac; and leaving managed storage (an ejection) with the person's own key, which only this
/// backing has. The app composes it in; nothing in ``DesktopVaults`` names it.
public struct ManagedStorageBacking: DesktopVaultBacking {
    /// The bucket signed with a key: ``DeviceAccess`` (the key in force) or, to check a key the person brings, that key.
    public typealias StoreFactory = @Sendable (_ credentials: any S3CredentialSource, _ scratch: URL) -> any VaultStore

    let client: CloudClient
    let bucketKeys: BucketKeyStore
    let makeStore: StoreFactory
    let clock: any DeviceAccessClock
    let accessSettings: DeviceAccess.Settings

    /// `vaultItems`: where the bucket key lives, the keychain group shared with the File Provider extension (the app
    /// passes ``VaultItems/app(lease:)``), the same items ``DesktopVaults`` keeps the vault keys in.
    public init(client: CloudClient, vaultItems: VaultItems, makeStore: StoreFactory? = nil,
                clock: any DeviceAccessClock = SystemDeviceAccessClock(), accessSettings: DeviceAccess.Settings = .init()) {
        self.client = client
        bucketKeys = BucketKeyStore(vaultItems: vaultItems)
        self.makeStore = makeStore ?? { credentials, scratch in S3Store(credentials: credentials, scratch: scratch) }
        self.clock = clock
        self.accessSettings = accessSettings
    }

    func installationID() throws(DesktopVaultError) -> String {
        guard let link = try? client.link(), link.state == .linked, let id = link.installationID else { throw .notReady(.unlinked) }
        return id
    }

    /// Whether `uid` left managed storage (recorded on this Mac: no cloud needed to know it).
    public func hasLeftManagedStorage(_ uid: String) -> Bool { (try? bucketKeys.hasLeftManagedStorage(uid)) == true }

    // MARK: DesktopVaultBacking

    /// Linked, and a plan with storage to write to.
    public func readiness() async -> DesktopVaultReadiness {
        guard (try? installationID()) != nil else { return .unlinked }
        do {
            let storage = try await client.storage()
            guard storage.entitlement.storageAccess == "full" else {
                return .noStorage(access: storage.entitlement.storageAccess, cause: storage.entitlement.cause)
            }
            return .ready
        } catch {
            let e = DeviceAccessError.from(error)
            return e == .unlinked ? .unlinked : .unavailable(e.message)
        }
    }

    /// This Mac's installation id (design/desktop-vaults.md, decision 5). A vault that left managed storage needs no link
    /// to Vaulthalla Cloud: it opens as the writer its record names.
    public func writerID(for uid: String, recorded: String?) async throws(DesktopVaultError) -> String {
        if let id = try? installationID() { return id }
        if let recorded, hasLeftManagedStorage(uid) { return recorded }
        throw .notReady(.unlinked)
    }

    /// Registered (a no-op check: enrollment registered the vault as this Mac's, decision 4), then its storage switched
    /// on. The bucket and its key follow in the vault's ``DeviceAccess``.
    public func place(_ uid: String, progress: @escaping @Sendable (DesktopVaultCreationStep) -> Void) async throws(DesktopVaultError) {
        do {
            progress(.registering)
            _ = try await client.registerDesktopVault(uid)
            progress(.switchingOn)
            _ = try await client.setManagedStorage(uid, enabled: true)
        } catch {
            throw DesktopVaultError.from(error)
        }
    }

    public func connect(_ uid: String, writer: String, scratch: URL) throws(DesktopVaultError) -> DesktopVaultConnection {
        let access: DeviceAccess
        do {
            access = try DeviceAccess(client: client, vaultUid: uid, installationID: writer, store: bucketKeys, clock: clock,
                                      settings: accessSettings)
        } catch {
            throw DesktopVaultError.from(error)
        }
        return DesktopVaultConnection(link: access, store: makeStore(access, scratch))
    }

    /// The vaults the cloud's view shows this Mac holding.
    public func placedHere() async throws(DesktopVaultError) -> [String] {
        let me = try installationID()
        do {
            return try await client.storage().vaults.filter { $0.desktop?.installationId == me }.map(\.vaultUid)
        } catch {
            throw DesktopVaultError.from(error)
        }
    }

    /// `DELETE /v1/vaults/{uid}/replica`: the cloud revokes this Mac's bucket key; the vault waits, unplaced, for the
    /// account holder.
    public func release(_ uid: String) async throws(DesktopVaultError) {
        do {
            try await client.releaseDesktopVault(uid)
        } catch {
            throw DesktopVaultError.from(error)
        }
    }

    // MARK: leaving managed storage (an ejection)

    /// The person's own key for a vault of `vaults` whose managed storage was ejected to them (the bucket is theirs now,
    /// in their own provider account; the cloud's short-lived key ends and the cloud gives no other). It is checked
    /// first, with reads only: the vault's current manifest root, fetched with this key, must open with the vault's keys
    /// under its uid and follow what this Mac has (``VaultBucketCheck``); nothing is written before that. Then it is kept
    /// where the bucket key lives (the keychain group shared with the File Provider extension) and the vault syncs with
    /// it; the cloud is never asked for a key for this vault again. The key is never logged, and no error carries it.
    public func useOwnKey(_ uid: String, keyID: String, secret: SecretBytes, in vaults: DesktopVaults)
        async throws(DesktopVaultError)
    {
        guard let session = await vaults.session(uid), let access = session.link as? DeviceAccess,
              let wire = Uid(base32: uid) else { throw .unknownVault }
        let id = keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard (1 ... 128).contains(id.count), id.allSatisfy(unreserved.contains) else { throw .invalidKey("key ID") }
        let printable = secret.withUnsafeBytes { b in (1 ... 256).contains(b.count) && b.allSatisfy { $0 > 0x20 && $0 < 0x7F } }
        guard printable else { throw .invalidKey("application key") }
        guard let location = await access.ownKeyLocation else { throw .stillManaged }
        let own = BucketKey(vaultUid: uid, keyID: id, access: "full", bucket: location.bucket, bucketID: location.bucketID,
                            s3Endpoint: location.s3Endpoint, region: location.region, expiresAt: BucketKey.noExpiry,
                            renewAfter: BucketKey.noExpiry, secret: secret, origin: .customer)
        let credentials = OwnKeyCredentials(own)  // records the provider's refusal, as S3Store reports a 401 or 403
        let probe = makeStore(credentials, vaults.registry.scratchURL(uid))
        let keys = KeychainVaultKeys(store: vaults.vaultKeys, uid: uid)
        let known = await session.knownHead()
        // Blocking requests: off Swift's cooperative pool, as every engine and store call.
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
            try await access.useOwnKey(own)
        } catch DeviceAccessError.forbidden {
            throw .stillManaged
        } catch {
            throw DesktopVaultError.from(error)
        }
        await session.ownKeyInUse()
    }
}

// MARK: - the link of a vault in managed storage

/// A vault in managed storage stays reachable while ``DeviceAccess`` renews its bucket key.
extension DeviceAccess: DesktopVaultLink {
    public func advance() async { _ = await step() }

    public func standing() -> DesktopVaultSession.Standing {
        let leaving: DesktopVaultSession.Leaving? = switch phase {
        case .leaving, .needsOwnKey, .ownStorage: DesktopVaultSession.Leaving(phase: phase, ejection: status.ejection)
        default: nil
        }
        let reach: DesktopVaultSession.Standing.Reach = switch phase {
        case .stopped(let stop): .stopped(stop)
        case .needsOwnKey(let need): .needsOwnKey(need)
        case .waiting(let e): withCredentials { _ in true } == true ? .inForce : .waiting(e)
        case .retrying(let e, _, _): withCredentials { _ in true } == true ? .inForce : .waiting(e)
        case .paused: withCredentials { _ in true } == true ? .inForce : .waiting(.paymentRequired(cause: nil))
        default: withCredentials { _ in true } == true ? .inForce : .waiting(nil)
        }
        return DesktopVaultSession.Standing(reach: reach, leaving: leaving)
    }

    public func refused() async {
        providerRefusedKey()
        _ = await step()
    }

    public func stopHolding() async throws(DesktopVaultError) {
        do {
            try await release()
        } catch {
            throw .cloud(error)
        }
    }
}
