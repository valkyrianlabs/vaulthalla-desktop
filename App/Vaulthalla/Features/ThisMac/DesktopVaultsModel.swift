import FileProvider
import Foundation
import Observation
import VHCloud
import VHCore
import VHRecovery
import VHReplica
import VHVault
import VHVaultAccess
import VHVaultKeys

/// This Mac's own vaults in the app (design/desktop-vaults.md; the local space of design/lite-node.md), behind
/// ``DesktopVaultsFeature`` (off by default: nothing here has run in a signed app). Owned by the app, not by Vaulthalla
/// Cloud: it lists this Mac's own records, opens a session for every vault this Mac holds (each starts its backing's
/// link), creates new ones, adopts one the person placed here, stops holding one, and shows each vault's state in words.
/// Its backing and recovery custody are the protocols ``DesktopVaults`` takes; the app composes Vaulthalla Cloud's.
@MainActor
@Observable
final class DesktopVaultsModel {
    private(set) var records: [DesktopVaultRecord] = []
    private(set) var states: [String: DesktopVaultSession.Status] = [:]
    private(set) var readiness: DesktopVaultReadiness?
    private(set) var creating: DesktopVaultCreationStep?
    private(set) var adoptable: [String] = []
    private(set) var problem: String?
    /// Vaults shown in Finder: their engine runs in the File Provider extension, not here.
    private(set) var inFinder: Set<String> = []

    @ObservationIgnored let vaults: DesktopVaults
    /// The person's own bucket (design/lite-node.md, step 6): the backing of vaults created with no Vaulthalla Cloud
    /// account, always offered.
    @ObservationIgnored let ownBucket: OwnBucketBacking
    /// Their per-vault recovery kits.
    @ObservationIgnored let kits: RecoveryKitCustody
    /// What a creation in the person's own bucket holds in memory (the kit's seed, the bucket's key as typed), forgotten
    /// on every way out of the flow and after a creation.
    @ObservationIgnored let ownFlow: OwnBucketCreationFlow
    /// Somewhere besides a file to save a kit, when it is available (1Password through the bundled helper); the app sets
    /// it: this Mac's space links nothing that spawns a process.
    @ObservationIgnored var kitKeeper: (any RecoveryKitKeeper)?
    /// AI apps' grants on these vaults: a vault this Mac stops holding loses them (the app sets it).
    @ObservationIgnored var aiApps: AIAppsAccessModel?
    /// Told when the vaults held here, or which Finder shows, may have changed (AI apps' tools list them).
    @ObservationIgnored var onVaultsChange: (() -> Void)?
    @ObservationIgnored private var observed: Set<String> = []
    @ObservationIgnored private var started = false
    /// Finder's domains were read (``inFinder``): until then no vault is opened, so none starts an engine here that the
    /// File Provider extension runs.
    @ObservationIgnored private var finderKnown = false
    @ObservationIgnored private var refusalObserver: KeyRefusalSignal.Observer?
    #if DEBUG
    /// PREVIEW DATA: made-up vaults, and nothing read, opened or sent (``preview(_:)``).
    @ObservationIgnored private var previewTree: DesktopVaultTree?
    #endif

    /// The keeping of vaults in Vaulthalla Cloud managed storage, with the account recovery key: every record that names
    /// no keeping (all of them before step 6).
    static let managedKeeping = "managed"

    /// `managed`: Vaulthalla Cloud's backing and custodian, when this build has a cloud client (nil: only the person's own
    /// bucket; vaults this Mac keeps in managed storage then wait for it). `vaultItems`: the vault keys' (and the bucket
    /// key's) keychain group shared with the File Provider extension, moved from the app-only group on first use; this
    /// app alone writes them (it holds the lease).
    init(managed: (backing: any DesktopVaultBacking, custody: any DesktopVaultRecoveryCustody)?, vaultItems: VaultItems) {
        let container = RegistryEnvironment.current().groupContainer ?? URL.applicationSupportDirectory
        let own = OwnBucketBacking(vaultItems: vaultItems, container: container)
        let registry = DesktopVaultRegistry(container: container)
        let kits = RecoveryKitCustody { uid in own.recoveryStore(uid, scratch: registry.scratchURL(uid)) }
        var keepings = [DesktopVaultKeeping.ownBucket(own, kits: kits)]
        if let managed {
            keepings.insert(DesktopVaultKeeping(id: Self.managedKeeping, backing: managed.backing, custody: managed.custody), at: 0)
        }
        ownBucket = own
        self.kits = kits
        ownFlow = OwnBucketCreationFlow(kits: kits, backing: own)
        vaults = DesktopVaults(keepings: keepings, unnamed: Self.managedKeeping, vaultItems: vaultItems, container: container)
        records = (try? vaults.registry.load()) ?? []
    }

    /// The vaults this Mac holds (not the ones it stopped holding), by name: this Mac's own records.
    var held: [DesktopVaultRecord] {
        records.filter { $0.hold == .holding }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The backing when it is Vaulthalla Cloud managed storage: what only it has (leaving it for the person's own
    /// storage account, and their own key after).
    private var managed: ManagedStorageBacking? { vaults.unnamedKeeping?.backing as? ManagedStorageBacking }

    /// Whether Vaulthalla Cloud managed storage is one of the ways this Mac can keep a new vault.
    var offersManagedStorage: Bool { managed != nil }

    /// Whether the vault left managed storage: its storage is in the person's own provider account. Known from this
    /// Mac's own records, whatever its link to the cloud.
    func hasLeft(_ uid: String) -> Bool { !inOwnBucket(uid) && managed?.hasLeftManagedStorage(uid) == true }

    /// Whether the vault was made in (or recovered into) the person's own bucket, recovered by its kit.
    func inOwnBucket(_ uid: String) -> Bool { record(uid)?.keeping == OwnBucketBacking.keepingID }

    func record(_ uid: String) -> DesktopVaultRecord? { records.first { $0.uid == uid } }

    /// Opens every vault this Mac holds, once per launch (the app starts it, whatever the cloud's link), and follows the
    /// File Provider extension's refusals. A vault whose backing can't be reached yet opens at a later ``refresh()``.
    func start() async {
        #if DEBUG
        if previewTree != nil { return }
        #endif
        guard !started else { return await refresh() }
        started = true
        inFinder = Set(((try? await NSFileProviderManager.domains()) ?? []).compactMap {
            DesktopVaultDomainID(identifier: $0.identifier.rawValue)?.vaultUid
        })
        finderKnown = true
        let vaults = vaults
        if refusalObserver == nil { refusalObserver = vaults.refusals.observe { Task { await vaults.followRefusals() } } }
        await refresh()
    }

    /// This Mac's records again, every held vault not open yet opened (its backing's link runs here; its engine too
    /// unless Finder shows it), and what the backing and the custodian say about creating and adopting.
    func refresh() async {
        #if DEBUG
        if previewTree != nil { return }
        #endif
        await vaults.followRefusals()
        records = await vaults.records()
        if finderKnown, let failed = await vaults.openHeld(inFinder: inFinder).values.first { problem = failed.sentence }
        await observeSessions()
        readiness = await vaults.readiness()
        adoptable = (try? await vaults.adoptable()) ?? []
        onVaultsChange?()
    }

    private func observeSessions() async {
        for r in await vaults.records() where !observed.contains(r.uid) {
            guard let session = await vaults.session(r.uid) else { continue }
            observed.insert(r.uid)
            let uid = r.uid
            _ = await session.observe { [weak self] status in
                Task { @MainActor in self?.states[uid] = status }
            }
        }
    }

    func create(name: String) async -> Bool {
        problem = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            problem = "Give the vault a name."
            return false
        }
        do throws(DesktopVaultError) {
            _ = try await vaults.create(name: trimmed) { step in Task { @MainActor [weak self] in self?.creating = step } }
            creating = nil
            await observeSessions()
            await refresh()
            return true
        } catch {
            creating = nil
            problem = error.sentence
            await refresh()
            return false
        }
    }

    func adopt(_ uid: String, name: String) async {
        do throws(DesktopVaultError) {
            _ = try await vaults.adopt(uid, name: name)
            await observeSessions()
            await refresh()
        } catch {
            problem = error.sentence
        }
    }

    func stopHolding(_ uid: String) async -> String? {
        do throws(DesktopVaultError) {
            if inFinder.contains(uid) { await setShownInFinder(uid, false) }
            try await vaults.stopHolding(uid)
            await refresh()
            return aiApps?.removeVault(uid)
        } catch {
            return error.sentence
        }
    }

    func holds(_ uid: String) -> Bool { records.contains { $0.uid == uid && $0.hold == .holding } }

    /// The name this Mac gave a vault it holds or held (no unlock needed: it is this Mac's own record).
    func name(_ uid: String) -> String? { records.first { $0.uid == uid }?.name }

    /// Renames a vault this Mac holds: here, in Finder, and its sealed label for the portal and other installations.
    func rename(_ uid: String, to name: String) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Give the vault a name." }
        do throws(DesktopVaultError) {
            try await vaults.rename(uid, to: trimmed)
        } catch {
            return error.sentence
        }
        records = await vaults.records()
        if inFinder.contains(uid) {
            // The domain's display name follows (adding a domain with the same identifier updates it).
            let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: DesktopVaultDomainID.prefix + uid),
                                              displayName: DesktopVaultDomainID.displayName(vault: trimmed))
            domain.supportsSyncingTrash = false
            try? await NSFileProviderManager.add(domain)
        }
        return nil
    }

    // MARK: thumbnails

    /// Where this Mac keeps previews of the vault's files (this Mac's own record; the default when never chosen).
    func thumbnails(_ uid: String) -> DesktopVaultThumbnails { records.first { $0.uid == uid }?.thumbnailChoice ?? .default }

    /// Records the person's choice; Off deletes the previews kept. Finder is asked to look at the vault again when it
    /// shows it (the extension answers from the new choice; Finder may keep previews it already drew until it asks).
    func setThumbnails(_ uid: String, _ choice: DesktopVaultThumbnails) async {
        do throws(DesktopVaultError) {
            try await vaults.setThumbnails(uid, choice)
        } catch {
            problem = error.sentence
        }
        records = await vaults.records()
        guard inFinder.contains(uid) else { return }
        let identifier = NSFileProviderDomainIdentifier(rawValue: DesktopVaultDomainID.prefix + uid)
        if let domain = try? await NSFileProviderManager.domains().first(where: { $0.identifier == identifier }) {
            try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
        }
    }

    // MARK: browsing (read-only)

    /// Whether the app can show the vault's files itself: it runs the vault's engine here (Finder doesn't show it).
    func browsable(_ uid: String) -> Bool { holds(uid) && !inFinder.contains(uid) }

    /// Moves each time the engine's change log does, so a browser reads the tree again.
    func revision(_ uid: String) -> UInt64 { states[uid]?.revision ?? 0 }

    /// The vault's folders and files as this Mac's engine holds them (the state file only, no network), in memory; nil
    /// while Finder runs the engine or the vault isn't open here yet. The engine is never kept past the read: Finder may
    /// take it at any time.
    func tree(_ uid: String) async -> DesktopVaultTree? {
        #if DEBUG
        if let previewTree { return previewTree }
        #endif
        guard browsable(uid), let session = await vaults.session(uid), let vault = await session.openedVault() else {
            return nil
        }
        return try? await DesktopVaultTree.load(from: vault)
    }

    /// The preview this Mac kept of `file`'s current version, opened with the vault's key; nil when the person turned
    /// previews off, none was made (the file was never in hand here), or the engine isn't here. Reads only.
    func keptThumbnail(_ uid: String, file: DesktopVaultTree.Item, pixels: Int) async -> Data? {
        guard browsable(uid), vaults.registry.makesThumbnails(uid), let generation = file.generation,
              let session = await vaults.session(uid), let vault = await session.openedVault() else { return nil }
        let directory = vaults.registry.thumbnailsURL(uid)
        let fileUID = file.uid
        return try? await vault.perform { v in
            v.keptThumbnail(in: directory, fileUID: fileUID, generation: generation, pixels: pixels)
        }
    }

    /// What the previews setting does, said beside it.
    static let thumbnailsLine =
        "Previews of your files are made on this Mac, kept encrypted on this Mac only, and never uploaded. Turning them off removes them."

    // MARK: leaving managed storage (an ejection)

    /// The vault's storage is being ejected to the person's own provider account, or was (nil otherwise).
    func leaving(_ uid: String) -> DesktopVaultSession.Leaving? { states[uid]?.leaving }

    /// Whether the vault can take the person's own key now (its storage is being ejected to them, or was).
    func takesOwnKey(_ uid: String) -> Bool { leaving(uid) != nil }

    /// The vault's storage in the person's own account, in words (the line ``DeviceAccessWording/leaving`` says).
    func leavingLine(_ uid: String) -> ManagedStorageWording.Line? {
        guard let l = leaving(uid) else { return nil }
        return DeviceAccessWording.leaving(l.phase, ejection: l.ejection, now: .now)
    }

    /// A short state for a vault that left managed storage.
    func leftState(_ uid: String) -> (label: String, tone: ManagedStorageWording.Tone) {
        switch leaving(uid)?.phase {
        case .ownStorage?: ("On your own key", .ok)
        case .needsOwnKey(.refused)?: ("Key refused", .danger)
        case .needsOwnKey?: ("Needs your key", .warn)
        case .leaving?: ("Moving", .info)
        default: ("Opening", .neutral)
        }
    }

    /// Whether the vault is paused until the person's own key.
    func needsOwnKey(_ uid: String) -> Bool {
        if case .needsOwnKey? = leaving(uid)?.phase { return true }
        return false
    }

    /// Checks the person's own key against the vault's bucket (reads only) and switches the vault to it. The secret goes
    /// straight into zeroing bytes and the keychain group shared with the Finder extension; it is never logged.
    func useOwnKey(_ uid: String, keyID: String, secret: String) async -> String? {
        let bytes = SecretBytes(Data(secret.utf8))
        do throws(DesktopVaultError) {
            if inOwnBucket(uid) {
                try await ownBucket.useOwnKey(uid, keyID: keyID, secret: bytes, in: vaults)
            } else {
                guard let managed else { return DesktopVaultError.unknownVault.sentence }
                try await managed.useOwnKey(uid, keyID: keyID, secret: bytes, in: vaults)
            }
        } catch {
            return error.sentence
        }
        if let s = await vaults.session(uid) { _ = await s.syncNow(force: true) }
        return nil
    }

    func sentence(_ uid: String) -> String? {
        if discardable(uid) {
            return "Its creation stopped before anything of it was stored, so it can't be finished: discard it and create the vault again. The recovery kit saved for it opens nothing; you can delete it."
        }
        if inFinder.contains(uid) {
            return "Shown in Finder: Finder syncs it; Vaulthalla renews its storage key while it runs. If Vaulthalla isn't running when the key expires, Finder pauses the vault until you open Vaulthalla; nothing is lost."
        }
        return states[uid]?.sentence
    }

    /// Shows the vault in Finder (a `desktop-<uid>` domain) or stops showing it. One engine per vault: while Finder
    /// shows it, the extension runs it and this app closes its own session; stopping gives it back here.
    func setShownInFinder(_ uid: String, _ shown: Bool) async {
        if shown, record(uid)?.creationUnfinished == true {
            problem = "Finder can show this vault once its creation is finished."
            return
        }
        let identifier = NSFileProviderDomainIdentifier(rawValue: DesktopVaultDomainID.prefix + uid)
        do {
            if shown {
                let name = records.first { $0.uid == uid }?.name ?? "Vault"
                await vaults.handOver(uid)
                let domain = NSFileProviderDomain(identifier: identifier, displayName: DesktopVaultDomainID.displayName(vault: name))
                domain.supportsSyncingTrash = false  // deletes go to the vault's own trash
                try await NSFileProviderManager.add(domain)
                inFinder.insert(uid)
                // As for server vaults: the background agent keeps Finder fresh while a vault is shown there.
                BackgroundAgent.update(hasDomains: true)
            } else {
                if let d = try await NSFileProviderManager.domains().first(where: { $0.identifier == identifier }) {
                    try await NSFileProviderManager.remove(d, mode: .preserveDirtyUserData)
                }
                inFinder.remove(uid)
                await vaults.takeBack(uid)
                await FinderVaults.updateAgent()
            }
        } catch {
            problem = "Finder refused (\(error.localizedDescription))."
        }
        onVaultsChange?()
    }

    // MARK: a vault in the person's own bucket, with a recovery kit

    /// A vault being created in the person's own bucket: its uid is chosen first, because its recovery kit names it.
    struct OwnDraft: Identifiable {
        let uid: Uid
        var id: String { uid.base32 }
    }

    /// Starts a creation: a fresh uid (its kit comes from ``kitDocument(_:)``).
    func startOwnVault() -> OwnDraft { OwnDraft(uid: Uid.random()) }

    /// The kit document of `draft`, made from a fresh seed each time: a kit saved before stops counting, so the person
    /// keeps the one confirmed last. Holds the seed: only for the file the person saves, or 1Password.
    func kitDocument(_ draft: OwnDraft) -> SecretBytes { kits.draft(for: draft.uid) }

    /// The flow of `draft` ended, whichever way (Cancel, the other storage chosen, the sheet closed): the draft's seed and
    /// checked bucket are forgotten, at once or when a creation in flight returns.
    func endOwnVault(_ draft: OwnDraft) { ownFlow.end(draft.id) }

    /// Whether `uid` is a creation that stopped before anything of it was stored (it can only be discarded).
    func discardable(_ uid: String) -> Bool { record(uid).map { vaults.discardable($0) } ?? false }

    /// Discards a creation that stopped before anything of it was stored. Nil when done.
    func discardUnfinished(_ uid: String) async -> String? {
        do throws(DesktopVaultError) {
            try await vaults.discardUnfinished(uid)
        } catch {
            return error.sentence
        }
        observed.remove(uid)
        states[uid] = nil
        await refresh()
        return aiApps?.removeVault(uid)
    }

    /// Checks the person's bucket for `draft` (empty, create-only writes, versions, conditional roots). Nil when it can
    /// keep the vault.
    func checkBucket(_ bucket: OwnBucket, for draft: OwnDraft) async -> String? {
        do throws(DesktopVaultError) {
            try await ownBucket.check(bucket, for: draft.id, scratch: vaults.registry.scratchURL(draft.id))
            return nil
        } catch {
            return error.sentence
        }
    }

    /// Whether the kit can be offered to 1Password now (set up in Settings ▸ 1Password).
    func kitKeeperAvailable() async -> Bool { await kitKeeper?.isAvailable() ?? false }

    /// Saves the kit of `draft` to 1Password as its own item, reads it back from there, and confirms it opens the vault's
    /// envelope. Nil when confirmed.
    func saveKitToOnePassword(_ document: SecretBytes, draft: OwnDraft, name: String) async -> String? {
        guard let keeper = kitKeeper else { return "1Password isn't set up on this Mac (Settings \u{25B8} 1Password)." }
        do {
            let back = try await keeper.save(document, uid: draft.id, name: name)
            try kits.confirm(draft.uid, readBack: back, savedIn: keeper.place)
            return nil
        } catch let e as DesktopVaultError {
            return e.sentence
        } catch {
            return "1Password didn't save the kit: \(error.localizedDescription)"
        }
    }

    /// What confirming a kit file found.
    enum KitFileCheck: Equatable {
        /// Read back and it opens the vault's envelope; `onThisMac`: it is on this Mac's own disk, lost with this Mac
        /// unless that folder is synced or backed up elsewhere (the person acknowledges it before creating).
        case confirmed(onThisMac: Bool)
        case refused(String)
    }

    /// Confirms the kit file the person saved at `url`: read again from there, it must open the vault's envelope; and
    /// says whether it is on this Mac's own disk (compared with the volume this app's own data is on).
    func confirmKitFile(_ url: URL, draft: OwnDraft) -> KitFileCheck {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard var data = try? Data(contentsOf: url) else { return .refused("The saved kit couldn't be read back from where you saved it.") }
        defer { data.resetBytes(in: 0 ..< data.count) }
        do throws(DesktopVaultError) {
            try kits.confirm(draft.uid, readBack: SecretBytes(data), savedIn: .file)
        } catch {
            return .refused(error.sentence)
        }
        let onThisMac = RecoveryKitFileLocation.lostWithThisMac(file: .of(url), thisMac: .of(vaults.registry.container))
        return .confirmed(onThisMac: onThisMac)
    }

    /// Where the kit of `draft` was confirmed saved (nil until it was).
    func kitConfirmed(_ draft: OwnDraft) -> DesktopVaultKitPlace? { kits.confirmedPlace(draft.id) }

    /// Creates the vault of `draft` in the person's checked bucket, its kit confirmed.
    func createOwn(_ draft: OwnDraft, name: String) async -> Bool {
        problem = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            problem = "Give the vault a name."
            return false
        }
        ownFlow.creationStarted(draft.id)
        do throws(DesktopVaultError) {
            _ = try await vaults.create(name: trimmed, uid: draft.uid, keeping: OwnBucketBacking.keepingID) { step in
                Task { @MainActor [weak self] in self?.creating = step }
            }
            ownFlow.creationEnded(draft.id, created: true)
            creating = nil
            await observeSessions()
            await refresh()
            return true
        } catch {
            ownFlow.creationEnded(draft.id, created: false)
            creating = nil
            problem = error.sentence
            await refresh()
            return false
        }
    }

    // MARK: recovering a vault from its kit

    /// The kits 1Password holds (no seed), when it is set up.
    func onePasswordKits() async throws -> [RecoveryKitListing] { try await kitKeeper?.kits() ?? [] }

    /// One kit from 1Password.
    func readOnePasswordKit(_ kit: RecoveryKitListing) async throws -> SecretBytes {
        guard let keeper = kitKeeper else { throw DesktopVaultError.notReady(.unavailable("1Password isn't set up on this Mac.")) }
        return try await keeper.read(kit)
    }

    /// Recovers the vault `document` (a kit file, or one read from 1Password) names from the person's `bucket`: its key
    /// versions from the envelopes in the bucket, opened with the kit; then the vault opens from the bucket and this Mac
    /// takes it over. Nothing of the old Mac is needed. Nil when recovered.
    func recover(_ document: SecretBytes, from place: DesktopVaultKitPlace, bucket: OwnBucket, name: String) async -> String? {
        let uids: [String]
        do throws(DesktopVaultError) {
            uids = try kits.supply(document, from: place)
        } catch {
            return error.sentence
        }
        guard let uid = uids.first(where: { !holds($0) }) else {
            kits.forgetSupplied()
            return "This Mac holds that vault already."
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do throws(DesktopVaultError) {
            try ownBucket.keepForRecovery(bucket, uid: uid)
            _ = try await vaults.adopt(uid, name: trimmed.isEmpty ? "Recovered vault" : trimmed, keeping: OwnBucketBacking.keepingID)
        } catch {
            ownBucket.abandonRecovery(uid)
            kits.forgetSupplied()
            return error.sentence
        }
        kits.forgetSupplied()
        kits.discard(uid)  // where its kit came from, noted in its record now
        await observeSessions()
        await refresh()
        return nil
    }

    // MARK: in words

    /// Where the vault's files are stored, for a vault in the person's own bucket.
    func ownStorageLine(_ uid: String) -> String {
        guard let location = ownBucket.location(uid) else { return "In your own bucket" }
        let host = URL(string: location.s3Endpoint)?.host ?? location.s3Endpoint
        return "In your own bucket \u{201C}\(location.bucket)\u{201D} (\(host))"
    }

    /// How the vault can be recovered without this Mac, from its record.
    func recoveryLine(_ uid: String) -> String {
        guard inOwnBucket(uid) else { return "Recoverable with your account's recovery key" }
        if record(uid)?.creationUnfinished == true {
            return "Not recoverable yet: its key isn't in your bucket until its creation finishes, so its kit can't recover it yet"
        }
        switch record(uid)?.kitSavedIn {
        case .onePassword?: return "Recoverable with its recovery kit, saved in 1Password"
        case .file?: return "Recoverable with its recovery kit, saved by you"
        case nil: return "Recoverable with its recovery kit"
        }
    }

    /// What creating a vault in the person's own bucket means, said before anything is made.
    static let ownLimits: [String] = [
        "Its files are encrypted on this Mac and kept in your bucket. Nobody else has its key: not Vaulthalla, not your storage provider.",
        "Its recovery kit is the only way to open it without this Mac. If this Mac is lost and the kit is too, nobody can open the vault, ever: its files stay in your bucket, unreadable.",
        "One Mac writes to it: this one. On another Mac, recover it from the bucket and the kit, and that Mac takes it over.",
        "No share links yet. Search finds files by name, on this Mac (Browse\u{2026}).",
    ]

    /// The creation's step in words.
    static func words(_ step: DesktopVaultCreationStep) -> String {
        switch step {
        case .makingKey: "Making the vault's key on this Mac\u{2026}"
        case .enrolling: "Wrapping it to your recovery key\u{2026}"
        case .registering: "Registering the vault\u{2026}"
        case .switchingOn: "Switching its storage on\u{2026}"
        case .waitingForStorage(let why): why.map { "Waiting: \($0.message)" } ?? "Waiting for its storage\u{2026}"
        case .gettingKey: "Getting the storage key\u{2026}"
        case .publishing: "Writing the vault's first state\u{2026}"
        case .done: "Done."
        }
    }

    /// What a Desktop-held vault can't do yet, said where it is created.
    static let limits: [String] = [
        "One Mac writes to it for now: this one. Another Mac gets it only when you move it there in the portal.",
        "No share links yet. Search finds files by name, on this Mac (Browse\u{2026}).",
        "Recovering it without this Mac needs your account's recovery key (the offline copy you saved).",
        "If this Mac is lost, changes it hadn't sent yet lose their names: the files' bytes stay in storage and come back under \u{201C}Recovered\u{201D}, without their names or folders.",
    ]
}

#if DEBUG
extension DesktopVaultsModel {
    /// PREVIEW DATA for DebugSnapshot (`-VHDebugThisMac full|empty`, with `-VHDebugSelect thisMac`).
    static func preview(_ scene: String) -> DesktopVaultsModel {
        let items = LeasedAccountItems(items: MemoryAccountItemStore(), lease: nil)
        let model = DesktopVaultsModel(managed: nil, vaultItems: VaultItems(shared: items))
        func id(_ digit: String) -> String { String(repeating: digit, count: 26) }
        func record(_ digit: String, _ name: String, kit: DesktopVaultKitPlace? = .onePassword, pending: Bool = false) -> DesktopVaultRecord {
            DesktopVaultRecord(uid: id(digit), name: name, createdAt: .now, published: !pending, adopted: false, hold: .holding,
                               keeping: OwnBucketBacking.keepingID, kitSavedIn: kit, pendingEnvelope: pending ? Data([1]) : nil)
        }
        func status(_ state: DesktopVaultSession.State, _ unpublished: Bool = false) -> DesktopVaultSession.Status {
            .init(state: state, unpublished: unpublished, lastSynced: .now, contentConflicts: 0, recovered: 0)
        }
        model.records = scene == "empty" ? [] : [
            record("a", "Family Papers (preview)"),
            record("b", "Scans from the house on Linden Street, 1998 to 2026 (preview)", kit: .file),
            record("c", "Studio Projects (preview)"),
            record("d", "Unfinished (preview)", pending: true),
        ]
        model.states = [id("a"): status(.upToDate), id("b"): status(.paused("the bucket can't be reached"), true),
                        id("c"): status(.needsOwnKey(.refused))]
        model.inFinder = [id("b")]
        if scene == "problem" { model.problem = "Finder refused (the operation couldn't be completed)." }
        func entry(_ n: Int, _ name: String, in parent: Int?, folder: Bool = false, size: Int = 0) -> [String: Any] {
            func uid(_ n: Int) -> String { String(repeating: "z", count: 25) + String(n) }
            var made: [String: Any] = ["uid": uid(n), "kind": folder ? EntryKind.directory.rawValue : EntryKind.file.rawValue, "name": name,
                                       "trashed": false, "mode": 0, "keyVersion": folder ? 0 : 1, "mtime": "2026-12-01T10:00:00Z", "versions": []]
            if let parent { made["parent"] = uid(parent) }
            if !folder { (made["size"], made["generation"], made["objectSize"]) = (size, "ab\(n)", size + 64) }
            return made
        }
        let entries = [entry(1, "", in: nil, folder: true), entry(2, "Insurance", in: 1, folder: true), entry(3, "Taxes", in: 1, folder: true),
                       entry(4, "Passport (preview).pdf", in: 1, size: 482_113), entry(5, "A letter with quite a long name, kept as it arrived (preview).txt", in: 1, size: 2_048),
                       entry(6, "House.pdf", in: 2, size: 91_022)]
        let decoded = (try? JSONSerialization.data(withJSONObject: entries)).flatMap { try? JSONDecoder().decode([VaultEntry].self, from: $0) }
        model.previewTree = DesktopVaultTree(rootUID: String(repeating: "z", count: 25) + "1", entries: decoded ?? [])
        return model
    }
}

extension AIAppsAccessModel {
    /// PREVIEW DATA: one app with a role and folder rules, one custom role; kept in memory.
    static func preview() -> AIAppsAccessModel {
        let model = AIAppsAccessModel(grants: AIAppGrants(store: AccessStore(items: MemoryAccountItemStore())))
        let uid = String(repeating: "a", count: 26)
        _ = model.setRole(.default, for: .claudeCode, on: uid)
        if let permission = model.permissions.first?.qualified {
            _ = model.setOverrides([PathOverride(permission: permission, glob: "/Taxes/**", effect: .deny)], for: .claudeCode, on: uid)
            _ = model.saveRole(id: nil, name: "Drafts writer (preview)", description: "Reads everything, writes under Drafts.", granted: [permission])
        }
        return model
    }
}
#endif
