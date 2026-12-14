public import Foundation
public import VHCloud
import VHCore
import VHRecovery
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

// MARK: - the lifecycle

/// The vaults this Mac holds itself (design/desktop-vaults.md; Desktop as a lite server, design/lite-node.md): creating
/// one (a new vault key made here and made recoverable through its ``DesktopVaultRecoveryCustody`` before anything is
/// stored; room made on its ``DesktopVaultBacking``; the first publish), opening one this Mac holds, taking over one the
/// person placed here from another Mac (its keys given back by the custodian), and stopping holding one. Each open vault
/// is a ``DesktopVaultSession``: its backing's link and its sync loop. The vaults, their keys and their records are this
/// Mac's: the backing and the custodian only keep ciphertext and recovery material.
public actor DesktopVaults {
    /// Where the vaults' ciphertext is kept (one backing for every vault until a backing is chosen per vault at
    /// creation, design/lite-node.md step 6).
    public nonisolated let backing: any DesktopVaultBacking
    /// Who can recover the vaults' keys without this Mac.
    public nonisolated let custody: any DesktopVaultRecoveryCustody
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
    public init(backing: any DesktopVaultBacking, custody: any DesktopVaultRecoveryCustody, vaultItems: VaultItems,
                container: URL, clock: any DeviceAccessClock = SystemDeviceAccessClock(),
                syncSettings: DesktopVaultSession.Settings = .init(), storageWait: TimeInterval = 120) {
        self.backing = backing
        self.custody = custody
        vaultKeys = VaultKeyStore(vaultItems: vaultItems)
        refusals = KeyRefusalSignal(container: container)
        registry = DesktopVaultRegistry(container: container)
        self.clock = clock
        self.syncSettings = syncSettings
        self.storageWait = storageWait
    }

    /// The vaults this Mac holds or held: its own records, whatever any backing or custodian can be reached.
    public func records() -> [DesktopVaultRecord] { (try? registry.load()) ?? [] }

    public func session(_ uid: String) -> DesktopVaultSession? { sessions[uid] }

    // MARK: readiness

    /// The custodian ready to make a new vault recoverable, then the backing ready to keep it.
    public func readiness() async -> DesktopVaultReadiness {
        let recovery = await custody.readiness()
        guard recovery == .ready else { return recovery }
        return await backing.readiness()
    }

    // MARK: creating

    /// Creates a vault named `name`. When its storage isn't ready within the wait, the vault is placed, recoverable and
    /// recorded, and its session finishes the creation once the storage is reachable.
    public func create(name: String, progress: @escaping @Sendable (DesktopVaultCreationStep) -> Void = { _ in })
        async throws(DesktopVaultError) -> DesktopVaultSession
    {
        let readiness = await readiness()
        guard readiness == .ready else { throw .notReady(readiness) }
        let uid = Uid.random()
        let text = uid.base32
        let me = try await backing.writerID(for: text, recorded: nil)
        do {
            // The key first, and only on this Mac until it is recoverable without it.
            progress(.makingKey)
            let key = newVaultKey()
            let envelope = try await custody.envelope(uid, version: 1, key: key)
            try vaultKeys.save(text, version: 1, key: key)
            try registry.save(DesktopVaultRecord(uid: text, name: name, createdAt: Date(), published: false, adopted: false,
                                                 hold: .holding, nodeID: me))
            // Recoverable before anything is stored, with this Mac's provenance of version 1.
            progress(.enrolling)
            try await custody.record(text, envelopes: [envelope], versions: [1], keys: vaultKeys, writer: me)
            try await backing.place(text, progress: progress)
            // Its name, sealed for the custodian's view of the account.
            await sendName(text)
            let session = try makeSession(text, name: name, writer: me, envelopes: [1: envelope])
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
                try await session.finishCreation()
            }
            progress(.done)
            return session
        } catch {
            throw DesktopVaultError.from(error)
        }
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
        let me = try await backing.writerID(for: uid, recorded: record.nodeID)
        guard (try? vaultKeys.versions(uid)) != nil else { throw .noKeyForVault }
        if record.nodeID == nil {  // the extension opens it as this Mac's writer too
            record.nodeID = me
            try? registry.save(record)
        }
        if !record.adopted { await custody.reattest(uid, keys: vaultKeys, writer: me) }
        await sendName(uid)  // a vault from before labels, or the account key rotated since: nothing if current
        // Another open of the same vault may have finished across the awaits above (the app's launch and a refresh):
        // one session per vault, so it is used. Nothing awaits from here until the session is recorded.
        if let s = sessions[uid] {
            if engine { await s.takeEngineBack() } else { await s.handOverEngine() }
            return s
        }
        let session = try makeSession(uid, name: record.name, writer: me, envelopes: [:])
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

    /// Vaults the backing places on this Mac that it has no keys for yet: placed here from another Mac.
    public func adoptable() async throws(DesktopVaultError) -> [String] {
        try await backing.placedHere().filter { (try? vaultKeys.versions($0)) == nil }
    }

    // MARK: adopting

    /// The person placed `uid` on this Mac (for managed storage, the portal's `PUT /v1/vaults/{uid}/desktop`): its keys
    /// come back from the custodian, then the vault opens from its storage (a re-anchor) and this Mac takes it over (its
    /// first publish names this Mac alone: one Mac writes a vault).
    public func adopt(_ uid: String, name: String) async throws(DesktopVaultError) -> DesktopVaultSession {
        let me = try await backing.writerID(for: uid, recorded: nil)
        guard try await backing.placedHere().contains(uid) else { throw .notHeldHere }
        let recovered = try await custody.recover(uid)
        guard let current = recovered.keys.keys.max() else { throw .noKeyForVault }
        do {
            for (version, key) in recovered.keys.sorted(by: { $0.key < $1.key }) {
                try vaultKeys.save(uid, version: version, key: key, makeCurrent: version == current)
            }
            // A vault this Mac held before keeps the thumbnail choice made for it here.
            try registry.save(DesktopVaultRecord(uid: uid, name: name, createdAt: Date(), published: true, adopted: true,
                                                 hold: .holding, nodeID: me, thumbnails: try? registry.record(uid)?.thumbnails))
        } catch {
            throw DesktopVaultError.from(error)
        }
        await sendName(uid)
        let session = try makeSession(uid, name: name, writer: me, envelopes: recovered.envelopes, joining: true)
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
        guard let record = try? registry.record(uid), record.hold == .holding else { return }
        do {
            guard let generation = try await custody.sendName(record.name, of: uid, sentFor: record.labelGeneration) else { return }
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
            try await backing.release(uid)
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
                             joining: Bool = false) throws(DesktopVaultError) -> DesktopVaultSession {
        let connection = try backing.connect(uid, writer: writer, scratch: registry.scratchURL(uid))
        return DesktopVaultSession(uid: uid, name: name, nodeID: writer, link: connection.link, store: connection.store,
                                   keys: KeychainVaultKeys(store: vaultKeys, uid: uid), registry: registry,
                                   envelopes: envelopes, joining: joining, settings: syncSettings)
    }
}
