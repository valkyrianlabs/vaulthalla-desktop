import Foundation
import Testing
import VHCore
import VHRecovery
@testable import VHVault
@testable import VHVaultEngine
import VHVaultKeys

/// A creation in the person's own bucket stopped at every step (design/lite-node.md, step 6, "Restartable"): the app
/// quits, the network drops, a PUT fails. Each ends either in a vault that opens from the bucket and its kit alone, or
/// in a clean discard; never in a vault whose kit opens nothing while This Mac says it is covered.
///
/// Worth: catches the envelope living only in memory between the seed being forgotten and the engine adding the key
/// (a relaunch then made the vault with no key, silently), a later open skipping the key because the engine's state
/// already existed, a failed place leaving a record and key that block another try, and a kit shown as covering a vault
/// before its envelope is in the bucket.
@Suite struct OwnBucketCreationTests {
    typealias Mac = OwnBucketVaultTests.Mac

    /// A draft whose kit is confirmed (read back as a file) and whose bucket was checked: ready to create.
    static func ready(_ mac: Mac, _ f: WireFixture) async throws -> (uid: Uid, kit: SecretBytes) {
        let uid = Uid.random()
        let kit = mac.kits.draft(for: uid)
        try mac.kits.confirm(uid, readBack: kit, savedIn: .file)
        try await mac.backing.check(OwnBucketVaultTests.bucket(f), for: uid.base32, scratch: mac.directory.appending(path: "probe"))
        return (uid, kit)
    }

    /// This Mac is gone: a new one with nothing but the bucket and the kit recovers the vault, and it lists `names`.
    static func recoverWithKitAlone(_ f: WireFixture, _ uid: Uid, _ kit: SecretBytes) async throws -> [String] {
        let other = try Mac(wire: f.wire)
        defer { other.cleanUp() }
        let vaults = other.vaults()
        try other.backing.keepForRecovery(OwnBucketVaultTests.bucket(f), uid: uid.base32)
        try other.kits.supply(kit, from: .file)
        let back = try await vaults.adopt(uid.base32, name: "Back", keeping: OwnBucketBacking.keepingID)
        let vault = try #require(await back.openedVault())
        let names = try await vault.perform { v throws(VaultError) in try v.list(try v.rootUID()).map(\.name) }
        await vaults.closeAll()
        return names.sorted()
    }

    static func write(_ session: DesktopVaultSession, _ name: String) async throws {
        try await #require(await session.openedVault()).perform { v throws(VaultError) in
            _ = try v.write(Data(name.utf8), parent: try v.rootUID(), name: name)
        }
        await session.noteChange()
        _ = await session.syncNow(force: true)
    }

    /// Opens the engine as a creation does and drops it at once: the vault made, its state written, no key added.
    static func engineMakesTheVault(_ mac: Mac, _ registry: DesktopVaultRegistry, _ uid: Uid, node: String) async throws
        -> OpenInfo.Anchor
    {
        let store = try mac.backing.connect(uid.base32, writer: node, scratch: registry.scratchURL(uid.base32)).store
        let keys = KeychainVaultKeys(store: VaultKeyStore(vaultItems: mac.items), uid: uid.base32)
        let made = try await Vault.open(uid: uid, store: store, keys: keys, stateURL: registry.stateURL(uid.base32), nodeID: node,
                                        createName: "Ledger", stateWrites: .unflushed)
        return made.info.anchor
    }

    // MARK: placing

    /// Placing fails (here: the bucket's check was forgotten): nothing is half-recorded, and the same confirmed kit
    /// creates the vault when Create is tried again.
    @Test func aPlaceThatFailsLeavesNothingAndTheSameKitCreatesItAgain() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let vaults = mac.vaults()
        let (uid, kit) = try await Self.ready(mac, f)
        mac.backing.forget(uid.base32)
        await #expect(throws: DesktopVaultError.notReady(.storageNotChecked)) {
            _ = try await vaults.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID)
        }
        #expect(await vaults.records().isEmpty && f.bucket.currentKeys.isEmpty)
        #expect(try VaultKeyStore(vaultItems: mac.items).versions(uid.base32) == nil)
        #expect(!FileManager.default.fileExists(atPath: vaults.registry.stateURL(uid.base32).path(percentEncoded: false)))

        try await mac.backing.check(OwnBucketVaultTests.bucket(f), for: uid.base32, scratch: mac.directory.appending(path: "probe"))
        let session = try await vaults.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID)
        try await Self.write(session, "a.txt")
        let record = try #require(await vaults.records().first)
        #expect(record.kitSavedIn == .file && !record.creationUnfinished)
        await vaults.closeAll()
        #expect(try await Self.recoverWithKitAlone(f, uid, kit) == ["a.txt"])
    }

    /// The app quits after the record is saved and before the bucket's key is kept: nothing can have reached the bucket,
    /// and the next launch offers a clean discard (refused for any vault that may have stored something).
    @Test func aCreationStoppedBeforePlacingIsDiscardedClean() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        // Stopped after the kit was confirmed, before Create: a relaunch knows of nothing, and the bucket is untouched.
        let (uid, _) = try await Self.ready(mac, f)
        #expect(await mac.vaults().records().isEmpty && f.bucket.currentKeys.isEmpty)

        let gate = Gate()
        let base = DesktopVaultKeeping.ownBucket(mac.backing, kits: mac.kits)
        let stalled = DesktopVaultKeeping(id: base.id, backing: StallingPlace(inner: mac.backing, gate: gate), custody: base.custody,
                                          envelopesInStorage: true, mark: base.mark)
        var sync = DesktopVaultSession.Settings()
        sync.automatic = false
        sync.stateWrites = .unflushed
        let quitting = DesktopVaults(keepings: [stalled], unnamed: "managed", vaultItems: mac.items,
                                     container: mac.directory.appending(path: "container"), syncSettings: sync, storageWait: 0)
        let creation = Task { try await quitting.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID) }
        await gate.waitUntilHeld()

        // The next launch: the record and the key are there, the envelope in the record, no bucket key ever kept.
        let relaunched = mac.vaults()
        let record = try #require(await relaunched.records().first)
        #expect(record.creationUnfinished && !record.published && relaunched.discardable(record))
        _ = await relaunched.openHeld()
        #expect(await relaunched.session(uid.base32)?.status.state != .upToDate)
        try await relaunched.discardUnfinished(uid.base32)
        #expect(await relaunched.records().isEmpty && f.bucket.currentKeys.isEmpty)
        #expect(try VaultKeyStore(vaultItems: mac.items).versions(uid.base32) == nil)

        await gate.open()
        _ = await creation.result
        await quitting.closeAll()
        await relaunched.closeAll()
    }

    /// A vault that reached its bucket can't be discarded: it finishes instead.
    @Test func aPlacedVaultIsNeverDiscarded() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let vaults = mac.vaults()
        let (uid, _) = try await Self.ready(mac, f)
        f.endpoint.hook = { _ in .dropBefore }
        _ = try await vaults.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID)
        let record = try #require(await vaults.records().first)
        #expect(record.creationUnfinished && !vaults.discardable(record))
        await #expect(throws: DesktopVaultError.self) { try await vaults.discardUnfinished(uid.base32) }
        #expect(await vaults.records().count == 1)
        await vaults.closeAll()
    }

    // MARK: after placing

    /// The network drops after the vault is placed: nothing reached the bucket, the seed is gone from memory, and the
    /// envelope is only in this Mac's record. The next launch finishes the creation from it: the vault opens from the
    /// bucket and the kit alone.
    @Test func aCreationStoppedAfterPlacingFinishesAtTheNextLaunch() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let (uid, kit) = try await Self.ready(mac, f)
        let first = mac.vaults()
        f.endpoint.hook = { _ in .dropBefore }
        _ = try await first.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID)
        #expect(f.bucket.currentKeys.isEmpty)
        #expect(!mac.kits.holdsAnything(of: uid.base32) && !mac.backing.holdsChecked(uid.base32))
        let stopped = try #require(await first.records().first)
        #expect(stopped.creationUnfinished && !stopped.published && stopped.kitSavedIn == .file)
        await first.closeAll()

        f.endpoint.hook = nil
        let relaunched = mac.vaults()
        _ = await relaunched.openHeld()
        let session = try #require(await relaunched.session(uid.base32))
        _ = await session.syncNow(force: true)
        try await Self.write(session, "a.txt")
        #expect(await session.status.state == .upToDate)
        let done = try #require(await relaunched.records().first)
        #expect(!done.creationUnfinished && done.published)
        await relaunched.closeAll()
        #expect(try await Self.recoverWithKitAlone(f, uid, kit) == ["a.txt"])
    }

    /// The app quits right after the engine made the vault (its state written) and before the key was added: the next
    /// open reports the engine's state, not a creation, and still adds the key from the record's envelope.
    @Test func aCreationStoppedAfterTheVaultWasMadeFinishes() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let (uid, kit) = try await Self.ready(mac, f)
        let first = mac.vaults()
        f.endpoint.hook = { _ in .dropBefore }
        _ = try await first.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID)
        await first.closeAll()
        f.endpoint.hook = nil

        // The engine makes the vault and the process ends before the key is added (the handle dropped, its lock with it).
        let node = try #require(await first.records().first?.nodeID)
        #expect(try await Self.engineMakesTheVault(mac, first.registry, uid, node: node) == .created)

        let relaunched = mac.vaults()
        _ = await relaunched.openHeld()
        let session = try #require(await relaunched.session(uid.base32))
        _ = await session.syncNow(force: true)
        try await Self.write(session, "b.txt")
        #expect(await session.status.state == .upToDate)
        #expect(try #require(await relaunched.records().first).creationUnfinished == false)
        await relaunched.closeAll()
        #expect(try await Self.recoverWithKitAlone(f, uid, kit) == ["b.txt"])
    }

    /// The envelope's PUT fails inside the engine's key add: the engine records nothing of the key, its state already
    /// exists, and This Mac never shows the kit covering the vault. The same session adds the key at its next round, and
    /// so would the next launch.
    @Test func aFailedEnvelopePutIsAddedAgainAndCoversOnlyOnceStored() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let (uid, kit) = try await Self.ready(mac, f)
        let vaults = mac.vaults()
        let envelopeSize = KEV1.fixedPrefixCount + 32 + KEV1.wrappedCount
        f.endpoint.hook = { l in l.method == "PUT" && l.key?.hasPrefix("objects/") == true && l.body.count == envelopeSize
            ? .status(500, code: "InternalError") : nil }
        let session = try await vaults.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID)
        #expect(f.endpoint.log.contains { $0.method == "PUT" && $0.body.count == envelopeSize })
        #expect(!f.bucket.currentKeys.contains("manifests/head"))
        let waiting = try #require(await vaults.records().first)
        #expect(waiting.creationUnfinished && !waiting.published)
        #expect(FileManager.default.fileExists(atPath: vaults.registry.stateURL(uid.base32).path(percentEncoded: false)))

        f.endpoint.hook = nil
        _ = await session.syncNow(force: true)
        try await Self.write(session, "c.txt")
        #expect(await session.status.state == .upToDate)
        #expect(try #require(await vaults.records().first).creationUnfinished == false)
        await vaults.closeAll()
        #expect(try await Self.recoverWithKitAlone(f, uid, kit) == ["c.txt"])
    }

    /// The envelope is in the bucket and the vault published, but reading it back fails: the record keeps it (the kit
    /// isn't shown covering the vault) until a later round reads it back.
    @Test func coverageWaitsForTheEnvelopeReadBack() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let (uid, _) = try await Self.ready(mac, f)
        let vaults = mac.vaults()
        let envelopeSize = KEV1.fixedPrefixCount + 32 + KEV1.wrappedCount
        let readBacks = Counter()
        f.endpoint.hook = { l in
            guard l.method == "GET", let key = l.key, key.hasPrefix("objects/"), l.headers["range"] == nil,
                  f.bucket.currentKeys.contains("manifests/head"),
                  (try? f.bucket.get(key, versionID: nil).bytes.count) == envelopeSize else { return nil }
            readBacks.add()
            return .dropBefore
        }
        let session = try await vaults.create(name: "Ledger", uid: uid, keeping: OwnBucketBacking.keepingID)
        #expect(readBacks.value > 0)
        let published = try #require(await vaults.records().first)
        #expect(published.published && published.creationUnfinished)
        f.endpoint.hook = nil
        _ = await session.syncNow(force: true)
        #expect(try #require(await vaults.records().first).creationUnfinished == false)
        await vaults.closeAll()
    }

    // MARK: memory

    /// Every way out of the flow forgets the seed and the bucket's key; one that ends while a creation runs waits for it;
    /// a creation that failed keeps them for another try until the flow ends.
    @Test func theFlowForgetsItsSecretsOnEveryExit() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let flow = OwnBucketCreationFlow(kits: mac.kits, backing: mac.backing)

        let (a, _) = try await Self.ready(mac, f)
        flow.end(a.base32)  // Cancel, another storage chosen, the sheet closed
        #expect(!mac.kits.holdsAnything(of: a.base32) && !mac.backing.holdsChecked(a.base32))

        let (b, _) = try await Self.ready(mac, f)
        flow.creationStarted(b.base32)
        flow.end(b.base32)  // closed while creating: what the creation uses stays until it returns
        #expect(mac.kits.holdsAnything(of: b.base32) && mac.backing.holdsChecked(b.base32))
        flow.creationEnded(b.base32, created: false)
        #expect(!mac.kits.holdsAnything(of: b.base32) && !mac.backing.holdsChecked(b.base32))

        let (c, _) = try await Self.ready(mac, f)
        flow.creationStarted(c.base32)
        flow.creationEnded(c.base32, created: false)  // failed, the sheet still open: kept for another try
        #expect(mac.kits.holdsAnything(of: c.base32) && mac.backing.holdsChecked(c.base32))
        flow.creationStarted(c.base32)
        flow.creationEnded(c.base32, created: true)
        #expect(!mac.kits.holdsAnything(of: c.base32) && !mac.backing.holdsChecked(c.base32))
    }
}

/// Holds a creation inside its backing's `place` until the test lets it go (the app "quits" there meanwhile).
actor Gate {
    private var held: CheckedContinuation<Void, Never>?
    private var arrived: CheckedContinuation<Void, Never>?
    private var isHeld = false

    func hold() async {
        await withCheckedContinuation { c in
            held = c
            isHeld = true
            arrived?.resume()
            arrived = nil
        }
    }

    func waitUntilHeld() async {
        if isHeld { return }
        await withCheckedContinuation { arrived = $0 }
    }

    func open() {
        held?.resume()
        held = nil
    }
}

/// The person's own bucket, whose `place` stops at the gate and then fails (what follows a quit never runs).
final class StallingPlace: DesktopVaultBacking, @unchecked Sendable {
    let inner: OwnBucketBacking
    let gate: Gate

    init(inner: OwnBucketBacking, gate: Gate) {
        self.inner = inner
        self.gate = gate
    }

    func readiness() async -> DesktopVaultReadiness { await inner.readiness() }
    func writerID(for uid: String, recorded: String?) async throws(DesktopVaultError) -> String {
        try await inner.writerID(for: uid, recorded: recorded)
    }
    func place(_ uid: String, progress: @escaping @Sendable (DesktopVaultCreationStep) -> Void) async throws(DesktopVaultError) {
        await gate.hold()
        throw .notReady(.unavailable("quit"))
    }
    func connect(_ uid: String, writer: String, scratch: URL) throws(DesktopVaultError) -> DesktopVaultConnection {
        try inner.connect(uid, writer: writer, scratch: scratch)
    }
    func placedHere() async throws(DesktopVaultError) -> [String] { try await inner.placedHere() }
    func release(_ uid: String) async throws(DesktopVaultError) { try await inner.release(uid) }
    func neverPlaced(_ uid: String) -> Bool { inner.neverPlaced(uid) }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// Worth: catches a kit file on this Mac's own disk passing as kept "off this Mac" (the warning then never shows), or a
/// USB drive or network share warned about as if it were this Mac's.
@Suite struct RecoveryKitFileLocationTests {
    typealias V = RecoveryKitFileLocation.Volume
    static let startup = V(identifier: "data", isInternal: true, isRemovable: false, isEjectable: false, isLocal: true)

    @Test func theStartupVolumeAndInternalDisksAreThisMacs() {
        let sameVolume = V(identifier: "data", isInternal: true, isRemovable: false, isEjectable: false, isLocal: true)
        let otherInternal = V(identifier: "second", isInternal: true, isRemovable: false, isEjectable: false, isLocal: true)
        let usb = V(identifier: "usb", isInternal: false, isRemovable: true, isEjectable: true, isLocal: true)
        let external = V(identifier: "ssd", isInternal: false, isRemovable: false, isEjectable: true, isLocal: true)
        let network = V(identifier: "smb", isInternal: false, isRemovable: false, isEjectable: false, isLocal: false)
        let unknown = V(identifier: nil, isInternal: nil, isRemovable: nil, isEjectable: nil, isLocal: nil)
        #expect(RecoveryKitFileLocation.lostWithThisMac(file: sameVolume, thisMac: Self.startup))
        #expect(RecoveryKitFileLocation.lostWithThisMac(file: otherInternal, thisMac: Self.startup))
        #expect(!RecoveryKitFileLocation.lostWithThisMac(file: usb, thisMac: Self.startup))
        #expect(!RecoveryKitFileLocation.lostWithThisMac(file: external, thisMac: Self.startup))
        #expect(!RecoveryKitFileLocation.lostWithThisMac(file: network, thisMac: Self.startup))
        #expect(RecoveryKitFileLocation.lostWithThisMac(file: unknown, thisMac: Self.startup))
    }

    /// The temporary folder is on this Mac's startup volume, as the app's container is: read from the system, it says so.
    @Test func aFileBesideThisMacsDataIsThisMacs() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "vh-kit-\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(RecoveryKitFileLocation.lostWithThisMac(file: .of(file), thisMac: .of(FileManager.default.temporaryDirectory)))
    }
}
