public import Foundation
public import VHCloud
import VHCore
public import VHRecovery
import OSLog

// MARK: - the switch

/// Desktop-held vaults are unfinished: nothing here has run in a signed app, so the whole feature (the This Mac section
/// and its vaults, starting each vault's backing link and engine, the Finder domains) stays behind this one switch, off
/// unless `defaults write sh.vaulthalla.app cloud.desktopVaults.enabled -bool YES`.
public enum DesktopVaultsFeature {
    public static let defaultsKey = "cloud.desktopVaults.enabled"

    public static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: defaultsKey) }
}

// MARK: - readiness and errors

/// Whether this Mac may create a Desktop-held vault now, and if not, where the person goes.
public enum DesktopVaultReadiness: Sendable, Equatable {
    case ready
    /// Not linked to Vaulthalla Cloud.
    case unlinked
    /// This Mac doesn't hold the account recovery key (Recovery Key: receive it, or create it).
    case noAccountKey
    /// No offline copy of the recovery key is confirmed (Recovery Key: print it or save it, then record it). The cloud
    /// refuses managed storage without one.
    case offlineCopyNeeded
    /// The plan gives no storage to write to (`storage_access` and its cause).
    case noStorage(access: String, cause: String)
    case unavailable(String)
    /// The vault's recovery kit isn't confirmed saved yet (a vault a recovery kit covers): nothing is stored before it is.
    case recoveryKitNotSaved
    /// The person's own bucket wasn't checked for this vault yet (or the check refused it).
    case storageNotChecked

    public var sentence: String {
        switch self {
        case .ready: "Ready."
        case .unlinked: "Link this Mac to your Vaulthalla Cloud account first."
        case .noAccountKey: "This Mac needs your account's recovery key first (Recovery Key)."
        case .offlineCopyNeeded:
            "Save an offline copy of your recovery key first (Recovery Key: print it or save it to 1Password). Without it, a vault kept only in managed storage couldn't be recovered if this Mac were lost."
        case .noStorage(let access, let cause):
            access == "read_delete" ? "Your plan is read-only right now (\(cause)): new vaults can't be stored."
                : "Your plan doesn't include managed storage right now (\(cause))."
        case .unavailable(let why): why
        case .recoveryKitNotSaved:
            "Save the vault's recovery kit first, and confirm you have it. Nothing of the vault is stored before that."
        case .storageNotChecked: "Check your bucket first: it must be empty and keep what a vault stores without overwriting it."
        }
    }
}

public enum DesktopVaultError: Error, Sendable, Equatable, CustomStringConvertible {
    case notReady(DesktopVaultReadiness)
    case cloud(DeviceAccessError)
    case vault(VaultError)
    /// The keychain refused (no credential lease, a damaged item).
    case keys(String)
    /// The cloud doesn't show this Mac holding the vault.
    case notHeldHere
    /// The cloud has no envelope of the vault this Mac's account key opens.
    case noKeyForVault
    case unknownVault
    /// The vault is still in Vaulthalla Cloud's managed storage: it takes no key of the person's own.
    case stillManaged
    /// The person's own key doesn't do (refused, another bucket, another vault...): nothing was switched.
    case ownKey(VaultBucketCheck.Refusal)
    /// What the person typed isn't a key (`what`: the key ID or the application key).
    case invalidKey(String)
    /// The recovery kit the person supplied is no kit, or names another vault.
    case kitUnreadable(String)
    /// None of the vault's key envelopes in its storage opens with the supplied kit.
    case kitOpensNoKey
    /// The person's own bucket can't keep a vault (``S3ProviderCheck``).
    case bucket(S3ProviderCheck.Refusal)

    public var description: String { "DesktopVaultError(\(sentence))" }

    public var sentence: String {
        switch self {
        case .notReady(let r): r.sentence
        case .cloud(let e): e.message
        case .vault(let e): e.sentence
        case .keys(let why): "This Mac's keychain refused the vault's key (\(why))."
        case .notHeldHere: "Vaulthalla Cloud doesn't show this Mac holding that vault. The account holder places it in the portal."
        case .noKeyForVault: "None of the vault's keys in Vaulthalla Cloud opens with this Mac's recovery key."
        case .unknownVault: "This Mac doesn't know that vault."
        case .stillManaged: "This vault is still in Vaulthalla Cloud's managed storage: it needs no key of yours."
        case .ownKey(let r): r.sentence
        case .invalidKey(let what): "That isn't a \(what) (copy it from your storage account, without spaces)."
        case .kitUnreadable(let why): "That isn't this vault's recovery kit (\(why))."
        case .kitOpensNoKey:
            "None of the vault's keys in its storage opens with that recovery kit. Check that the kit and the bucket are the same vault's."
        case .bucket(let refusal): refusal.sentence
        }
    }

    static func from(_ e: any Error) -> DesktopVaultError {
        if let e = e as? DesktopVaultError { return e }
        if let e = e as? VaultError { return .vault(e) }
        if let e = e as? AccountItemError { return .keys(String(describing: e)) }
        if e is CredentialOwnershipError { return .keys("another part of Vaulthalla owns this Mac's credentials") }
        return .cloud(DeviceAccessError.from(e))
    }
}

/// Where a creation is.
public enum DesktopVaultCreationStep: Sendable, Equatable {
    case makingKey
    case enrolling
    case registering
    case switchingOn
    case waitingForStorage(DeviceAccessError?)
    case gettingKey
    case publishing
    case done
}

// MARK: - how a vault is kept

/// How one vault is kept: where its ciphertext is (its backing) and who can recover its key without this Mac (its
/// custodian), chosen per vault when it is created or recovered and named in this Mac's record of it
/// (``DesktopVaultRecord/keeping``). Vaulthalla Cloud's managed storage with the account recovery key is one keeping; the
/// person's own bucket with a per-vault recovery kit is another (design/lite-node.md, step 6).
public struct DesktopVaultKeeping: Sendable {
    public let id: String
    public let backing: any DesktopVaultBacking
    public let custody: any DesktopVaultRecoveryCustody
    /// What the keeping notes in a vault's record when it creates or recovers one (the File Provider extension reads
    /// the record too).
    public let mark: @Sendable (inout DesktopVaultRecord) -> Void
    /// The custodian's envelopes live only in the vault's own storage (a recovery kit: nobody else is given them). A
    /// creation then keeps the first envelope in this Mac's record until it is confirmed in the storage
    /// (``DesktopVaultRecord/pendingEnvelope``), places the vault before the custodian lets go of what made it (a kit's
    /// seed), and undoes itself when placing fails. False for a custodian that holds the envelopes itself (the account
    /// recovery key in Vaulthalla Cloud), whose creation is as it always was.
    public let envelopesInStorage: Bool

    public init(id: String, backing: any DesktopVaultBacking, custody: any DesktopVaultRecoveryCustody,
                envelopesInStorage: Bool = false, mark: @escaping @Sendable (inout DesktopVaultRecord) -> Void = { _ in }) {
        self.id = id
        self.backing = backing
        self.custody = custody
        self.envelopesInStorage = envelopesInStorage
        self.mark = mark
    }
}

// MARK: - the lifecycle

/// The vaults this Mac holds itself (design/desktop-vaults.md; Desktop as a lite server, design/lite-node.md): creating
/// one (a new vault key made here and made recoverable through its ``DesktopVaultRecoveryCustody`` before anything is
/// stored; room made on its ``DesktopVaultBacking``; the first publish), opening one this Mac holds, taking over one the
/// person placed here from another Mac (its keys given back by the custodian), and stopping holding one. Each open vault
/// is a ``DesktopVaultSession``: its backing's link and its sync loop. The vaults, their keys and their records are this
/// Mac's: the backing and the custodian only keep ciphertext and recovery material.
public actor DesktopVaults {
    /// Every way this Mac keeps its vaults: a backing and a custodian each, chosen per vault (design/lite-node.md, step 6).
    public nonisolated let keepings: [DesktopVaultKeeping]
    /// The keeping of records that name none (``DesktopVaultRecord/keeping`` nil): every record written before the
    /// choice existed. A record names its keeping only when it is another.
    public nonisolated let unnamed: String
    nonisolated let vaultKeys: VaultKeyStore
    public nonisolated let registry: DesktopVaultRegistry
    let clock: any DeviceAccessClock
    let syncSettings: DesktopVaultSession.Settings
    /// How long a creation waits for the vault's storage before it returns (the vault then finishes on its own).
    let storageWait: TimeInterval
    private(set) var sessions: [String: DesktopVaultSession] = [:]
    /// The File Provider extension's word that the storage refused a vault's credentials.
    public nonisolated let refusals: KeyRefusalSignal
    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "vault.desktop")

    /// `vaultItems`: where the vault keys live, the keychain group shared with the File Provider extension (the app passes
    /// ``VaultItems/app(lease:)``). `container`: the app group container (the registry, the state files, the signals).
    /// `keepings`: how this Mac may keep its vaults; `unnamed`: the id of the one records naming none belong to (it may be
    /// absent: those vaults then wait until it is there, as a managed vault waits for the cloud).
    public init(keepings: [DesktopVaultKeeping], unnamed: String, vaultItems: VaultItems, container: URL,
                clock: any DeviceAccessClock = SystemDeviceAccessClock(), syncSettings: DesktopVaultSession.Settings = .init(),
                storageWait: TimeInterval = 120) {
        self.keepings = keepings
        self.unnamed = unnamed
        vaultKeys = VaultKeyStore(vaultItems: vaultItems)
        refusals = KeyRefusalSignal(container: container)
        registry = DesktopVaultRegistry(container: container)
        self.clock = clock
        self.syncSettings = syncSettings
        self.storageWait = storageWait
    }

    /// One keeping for every vault (its records name none).
    public init(backing: any DesktopVaultBacking, custody: any DesktopVaultRecoveryCustody, vaultItems: VaultItems,
                container: URL, clock: any DeviceAccessClock = SystemDeviceAccessClock(),
                syncSettings: DesktopVaultSession.Settings = .init(), storageWait: TimeInterval = 120) {
        self.init(keepings: [DesktopVaultKeeping(id: "", backing: backing, custody: custody)], unnamed: "",
                  vaultItems: vaultItems, container: container, clock: clock, syncSettings: syncSettings,
                  storageWait: storageWait)
    }

    /// The keeping `id` names (nil: the unnamed one).
    public nonisolated func keeping(_ id: String?) -> DesktopVaultKeeping? {
        let wanted = id ?? unnamed
        return keepings.first { $0.id == wanted }
    }

    /// The keeping of records that name none, when this Mac has it.
    public nonisolated var unnamedKeeping: DesktopVaultKeeping? { keeping(nil) }

    /// The keeping a vault's record names.
    public nonisolated func keeping(of record: DesktopVaultRecord) -> DesktopVaultKeeping? { keeping(record.keeping) }

    private func keeping(for uid: String) throws(DesktopVaultError) -> DesktopVaultKeeping {
        guard let record = try? registry.record(uid) else { throw .unknownVault }
        guard let k = keeping(of: record) else { throw .notReady(.unavailable("This Mac can't reach where this vault is kept right now.")) }
        return k
    }

    private func required(_ id: String?) throws(DesktopVaultError) -> DesktopVaultKeeping {
        guard let k = keeping(id) else { throw .notReady(.unavailable("That way of keeping a vault isn't available on this Mac.")) }
        return k
    }

    /// The vaults this Mac holds or held: its own records, whatever any backing or custodian can be reached.
    public func records() -> [DesktopVaultRecord] { (try? registry.load()) ?? [] }

    public func session(_ uid: String) -> DesktopVaultSession? { sessions[uid] }

    // MARK: readiness

    /// The custodian of `keeping` (nil: the unnamed one) ready to make a new vault recoverable, then its backing ready to
    /// keep it.
    public func readiness(keeping id: String? = nil) async -> DesktopVaultReadiness {
        guard let k = keeping(id) else { return .unavailable("That way of keeping a vault isn't available on this Mac.") }
        let recovery = await k.custody.readiness()
        guard recovery == .ready else { return recovery }
        return await k.backing.readiness()
    }

    // MARK: creating

    /// Creates a vault named `name`, kept as `keeping` says (nil: the unnamed keeping). `uid`: the vault's uid when it was
    /// chosen before (a recovery kit names it, and is confirmed saved before anything is stored); a fresh one otherwise.
    /// When its storage isn't ready within the wait, the vault is placed, recoverable and recorded, and its session
    /// finishes the creation once the storage is reachable.
    public func create(name: String, uid chosen: Uid? = nil, keeping id: String? = nil,
                       progress: @escaping @Sendable (DesktopVaultCreationStep) -> Void = { _ in })
        async throws(DesktopVaultError) -> DesktopVaultSession
    {
        let k = try required(id)
        let readiness = await readiness(keeping: id)
        guard readiness == .ready else { throw .notReady(readiness) }
        let backing = k.backing, custody = k.custody
        let uid = chosen ?? Uid.random()
        let text = uid.base32
        guard (try? registry.record(text)) == nil else { throw .notReady(.unavailable("This Mac already knows a vault with that id.")) }
        let me = try await backing.writerID(for: text, recorded: nil)
        do {
            // The key first, and only on this Mac until it is recoverable without it.
            progress(.makingKey)
            let key = newVaultKey()
            let envelope = try await custody.envelope(uid, version: 1, key: key)
            var record = DesktopVaultRecord(uid: text, name: name, createdAt: Date(), published: false, adopted: false,
                                            hold: .holding, nodeID: me, keeping: k.id == unnamed ? nil : k.id,
                                            pendingEnvelope: k.envelopesInStorage ? envelope : nil)
            k.mark(&record)
            if k.envelopesInStorage {
                // Restartable at every step: from here the envelope is in this Mac's record until the engine added the key
                // and the envelope was read back from the storage, and a later open finishes the creation from it. A
                // place that fails undoes everything, while the custodian still holds what made the envelope (a kit's
                // seed), so the same kit creates the vault when Create is tried again.
                do {
                    try vaultKeys.save(text, version: 1, key: key)
                    try registry.save(record)
                    try await backing.place(text, progress: progress)
                } catch {
                    forget(text)
                    throw error
                }
                progress(.enrolling)
                try await custody.record(text, envelopes: [envelope], versions: [1], keys: vaultKeys, writer: me)
            } else {
                try vaultKeys.save(text, version: 1, key: key)
                try registry.save(record)
                // Recoverable before anything is stored, with this Mac's provenance of version 1.
                progress(.enrolling)
                try await custody.record(text, envelopes: [envelope], versions: [1], keys: vaultKeys, writer: me)
                try await backing.place(text, progress: progress)
            }
            // Its name, sealed for the custodian's view of the account.
            await sendName(text)
            let session = try makeSession(text, name: name, writer: me, envelopes: [1: envelope], keeping: k)
            sessions[text] = session
            await session.start()
            progress(.waitingForStorage(nil))
            let deadline = clock.now + storageWait
            while clock.now < deadline {
                let reach = await session.link.standing().reach
                if case .inForce = reach { break }
                if case .stopped = reach { break }
                if case .waiting(let why) = reach { progress(.waitingForStorage(why)) }
                try? await clock.sleep(until: clock.now + 1)
            }
            progress(.gettingKey)
            if case .inForce = await session.link.standing().reach {
                progress(.publishing)
                do throws(VaultError) {
                    try await session.finishCreation()
                } catch where k.envelopesInStorage {
                    // Recorded and placed, its envelope kept here: the session finishes it at a later round or launch,
                    // and its state says why it hasn't yet.
                    Self.log.notice("create: finishes later: \(error.name, privacy: .public)")
                }
            }
            progress(.done)
            return session
        } catch {
            throw DesktopVaultError.from(error)
        }
    }

    /// Discards a creation that stopped before anything of the vault was stored (its backing never had it: for the
    /// person's own bucket, this Mac never kept its key, so nothing was written there): this Mac's record, the vault's
    /// key and its local files go. Refused for any other vault.
    public func discardUnfinished(_ uid: String) async throws(DesktopVaultError) {
        guard let record = try? registry.record(uid), discardable(record) else {
            throw .notReady(.unavailable("Only a vault whose creation stopped before anything of it was stored can be discarded."))
        }
        await sessions.removeValue(forKey: uid)?.close()
        forget(uid)
    }

    /// Whether `record` is a creation that stopped before anything of it was stored (``discardUnfinished(_:)``).
    public nonisolated func discardable(_ record: DesktopVaultRecord) -> Bool {
        record.creationUnfinished && !record.published && record.hold == .holding
            && keeping(of: record)?.backing.neverPlaced(record.uid) == true
    }

    /// Forgets a vault nothing of which was stored: its keys, record and local files.
    private func forget(_ uid: String) {
        try? vaultKeys.delete(uid)
        try? registry.remove(uid)
    }

    // MARK: opening

    /// Opens a vault this Mac holds (its keys in the keychain): the state file, else a re-anchor from its storage.
    /// `engine` false: only its backing's link runs here (Finder shows the vault, so the extension runs the engine with
    /// the credentials this Mac keeps current in the shared group).
    public func open(_ uid: String, engine: Bool = true) async throws(DesktopVaultError) -> DesktopVaultSession {
        if let s = sessions[uid] {
            if engine { await s.takeEngineBack() } else { await s.handOverEngine() }
            return s
        }
        guard var record = try? registry.record(uid), record.hold == .holding else { throw .unknownVault }
        let k = try keeping(for: uid)
        let me = try await k.backing.writerID(for: uid, recorded: record.nodeID)
        guard (try? vaultKeys.versions(uid)) != nil else { throw .noKeyForVault }
        if record.nodeID == nil {  // the extension opens it as this Mac's writer too
            record.nodeID = me
            try? registry.save(record)
        }
        if !record.adopted { await k.custody.reattest(uid, keys: vaultKeys, writer: me) }
        await sendName(uid)  // a vault from before labels, or the account key rotated since: nothing if current
        // Another open of the same vault may have finished across the awaits above (the app's launch and a refresh):
        // one session per vault, so it is used. Nothing awaits from here until the session is recorded.
        if let s = sessions[uid] {
            if engine { await s.takeEngineBack() } else { await s.handOverEngine() }
            return s
        }
        let session = try makeSession(uid, name: record.name, writer: me, envelopes: [:], keeping: k)
        sessions[uid] = session
        if !engine { await session.handOverEngine() }
        await session.start()
        return session
    }

    /// Finder shows `uid`: the extension runs its engine; this Mac keeps its storage reachable.
    public func handOver(_ uid: String) async { await sessions[uid]?.handOverEngine() }

    /// Finder no longer shows `uid`: the engine runs here again.
    public func takeBack(_ uid: String) async { await sessions[uid]?.takeEngineBack() }

    /// Follows the extension's refusals (the storage refused a vault's credentials, 401/403): its link looks again at
    /// once. Called at launch, on every signal, and on the app's refreshes.
    public func followRefusals() async {
        for r in refusals.take() {
            await sessions[r.vaultUid]?.link.refused()
        }
    }

    /// Opens every vault this Mac holds that isn't open yet (the app's launch, and each refresh). `inFinder`: the vaults
    /// Finder shows, whose engine the extension runs.
    public func openHeld(inFinder: Set<String> = []) async -> [String: DesktopVaultError] {
        var failed: [String: DesktopVaultError] = [:]
        for r in records() where r.hold == .holding && sessions[r.uid] == nil {
            do throws(DesktopVaultError) { _ = try await open(r.uid, engine: !inFinder.contains(r.uid)) } catch { failed[r.uid] = error }
        }
        return failed
    }

    /// Vaults the unnamed keeping's backing places on this Mac that it has no keys for yet: placed here from another Mac.
    public func adoptable() async throws(DesktopVaultError) -> [String] {
        guard let k = unnamedKeeping else { return [] }
        return try await k.backing.placedHere().filter { (try? vaultKeys.versions($0)) == nil }
    }

    // MARK: adopting

    /// The person placed `uid` on this Mac (for managed storage, the portal's `PUT /v1/vaults/{uid}/desktop`): its keys
    /// come back from the custodian, then the vault opens from its storage (a re-anchor) and this Mac takes it over (its
    /// first publish names this Mac alone: one Mac writes a vault).
    ///
    /// `keeping` (nil: the unnamed one) is how it is kept from now on; for a recovery kit, the kit the person supplied
    /// and their bucket give the keys back with this Mac gone.
    public func adopt(_ uid: String, name: String, keeping id: String? = nil) async throws(DesktopVaultError) -> DesktopVaultSession {
        let k = try required(id)
        if let held = try? registry.record(uid), held.hold == .holding, (try? vaultKeys.versions(uid)) != nil {
            throw .notReady(.unavailable("This Mac holds that vault already."))
        }
        let me = try await k.backing.writerID(for: uid, recorded: nil)
        guard try await k.backing.placedHere().contains(uid) else { throw .notHeldHere }
        let recovered = try await k.custody.recover(uid)
        guard let current = recovered.keys.keys.max() else { throw .noKeyForVault }
        do {
            for (version, key) in recovered.keys.sorted(by: { $0.key < $1.key }) {
                try vaultKeys.save(uid, version: version, key: key, makeCurrent: version == current)
            }
            // A vault this Mac held before keeps the thumbnail choice made for it here.
            var record = DesktopVaultRecord(uid: uid, name: name, createdAt: Date(), published: true, adopted: true,
                                            hold: .holding, nodeID: me, thumbnails: try? registry.record(uid)?.thumbnails,
                                            keeping: k.id == unnamed ? nil : k.id)
            k.mark(&record)
            try registry.save(record)
        } catch {
            throw DesktopVaultError.from(error)
        }
        await sendName(uid)
        let session = try makeSession(uid, name: name, writer: me, envelopes: recovered.envelopes, joining: true, keeping: k)
        sessions[uid] = session
        await session.start()
        return session
    }

    // MARK: the name

    /// Renames a vault this Mac holds: the name this Mac and Finder show, and the name the custodian's view of the account
    /// shows (for the account recovery key, its sealed label). The vault's own manifest keeps the name it was created
    /// with: the engine's C API has no vault rename (vl-vaultfmt `docs/engine.md`).
    public func rename(_ uid: String, to name: String) async throws(DesktopVaultError) {
        guard var record = try? registry.record(uid), record.hold == .holding else { throw .unknownVault }
        record.name = name
        record.labelGeneration = nil  // sent again below, sealed with the new name
        do { try registry.save(record) } catch { throw .keys(String(describing: error)) }
        await sendName(uid)
    }

    /// Sends the vault's name to its custodian unless it has it for the current generation already. Best effort: a
    /// failure is logged and tried at the next open.
    func sendName(_ uid: String) async {
        guard let record = try? registry.record(uid), record.hold == .holding, let k = keeping(of: record) else { return }
        do {
            guard let generation = try await k.custody.sendName(record.name, of: uid, sentFor: record.labelGeneration) else { return }
            if var r = try registry.record(uid) {
                r.labelGeneration = generation
                try registry.save(r)
            }
        } catch {
            Self.log.notice("label: not sent yet: \(DeviceAccessError.from(error).name, privacy: .public)")
        }
    }

    // MARK: thumbnails

    /// The person's choice of where this Mac keeps thumbnails of `uid`'s files (``DesktopVaultThumbnails``): a local
    /// preference in this Mac's record, which the File Provider extension reads; never sent anywhere. Off deletes the
    /// ones kept, and none are made again until they are turned back on (starting empty).
    public func setThumbnails(_ uid: String, _ choice: DesktopVaultThumbnails) throws(DesktopVaultError) {
        guard let record = try? registry.record(uid), record.hold == .holding else { throw .unknownVault }
        do {
            try registry.setThumbnails(uid, choice)
        } catch {
            throw .vault(VaultError(local: "record_write", "This Mac couldn't save the vault's setting. Nothing changed."))
        }
    }

    // MARK: releasing

    /// This Mac stops holding `uid`: its backing lets go of it (for managed storage, the cloud revokes the bucket key and
    /// the vault waits, unplaced, for the account holder). Local files, the state and the keys stay (the keys are
    /// recovery material); the thumbnails this Mac made of its files are deleted (nothing shows them any more, and they
    /// are made again if the vault comes back).
    public func stopHolding(_ uid: String) async throws(DesktopVaultError) {
        if let s = sessions.removeValue(forKey: uid) {
            try await s.release()
        } else {
            try await keeping(for: uid).backing.release(uid)
        }
        do {
            if var r = try registry.record(uid) {
                r.hold = .released
                try registry.save(r)
            }
        } catch {
            throw DesktopVaultError.from(error)
        }
        registry.removeThumbnails(uid)  // after the hold is recorded: the extension makes none for a released vault
    }

    /// Closes one vault's session (the File Provider extension takes the vault over: one engine per vault).
    public func close(_ uid: String) async {
        await sessions.removeValue(forKey: uid)?.close()
    }

    public func closeAll() async {
        for s in sessions.values { await s.close() }
        sessions = [:]
    }

    private func makeSession(_ uid: String, name: String, writer: String, envelopes: [UInt32: Data],
                             joining: Bool = false, keeping k: DesktopVaultKeeping) throws(DesktopVaultError) -> DesktopVaultSession {
        let connection = try k.backing.connect(uid, writer: writer, scratch: registry.scratchURL(uid))
        return DesktopVaultSession(uid: uid, name: name, nodeID: writer, link: connection.link, store: connection.store,
                                   keys: KeychainVaultKeys(store: vaultKeys, uid: uid), registry: registry,
                                   envelopes: envelopes, joining: joining, settings: syncSettings)
    }
}
