import Foundation
import Testing
import VHCore
import VHRecovery
@testable import VHVault
@testable import VHVaultEngine
import VHVaultKeys

/// A vault created with no Vaulthalla Cloud account (design/lite-node.md, step 6): the person's own bucket (the real
/// `S3Store` in its immutable layout, over the in-memory S3 wire) and a per-vault recovery kit, through ``DesktopVaults``.
///
/// Worth: catches a vault stored before its kit was confirmed, a kit that doesn't recover it, a bucket used without the
/// provider check, and a recovery that leans on anything this Mac kept: the "Mac gone" test throws every local file,
/// keychain item and object away and recovers the vault from the bucket and the kit alone.
@Suite struct OwnBucketVaultTests {
    struct Mac {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vh-own-\(UUID().uuidString)")
        let items: VaultItems
        let backing: OwnBucketBacking
        let kits: RecoveryKitCustody

        init(wire: S3Wire) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let lease = CredentialLease(forRegistry: directory.appending(path: "nodes.json"), holder: "test")
            try lease.acquire()
            items = VaultItems(shared: LeasedAccountItems(items: MemoryAccountItemStore(), lease: lease))
            let container = directory.appending(path: "container")
            let backing = OwnBucketBacking(vaultItems: items, container: container) { c, scratch, p in
                S3Store(credentials: c, scratch: scratch, bounds: .init(), persistence: p, transport: wire)
            }
            let registry = DesktopVaultRegistry(container: container)
            self.backing = backing
            kits = RecoveryKitCustody { uid in backing.recoveryStore(uid, scratch: registry.scratchURL(uid)) }
        }

        func vaults() -> DesktopVaults {
            var sync = DesktopVaultSession.Settings()
            sync.automatic = false
            sync.stateWrites = .unflushed
            return DesktopVaults(keepings: [.ownBucket(backing, kits: kits)], unnamed: "managed", vaultItems: items,
                                 container: directory.appending(path: "container"), syncSettings: sync, storageWait: 0)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    static func bucket(_ f: WireFixture, keyID: String = "AK1") -> OwnBucket {
        OwnBucket(endpoint: S3Wire.endpointURL, region: "us-west-004", bucket: f.endpoint.name, keyID: keyID,
                  secret: SecretBytes(Array("secret-\(keyID)".utf8)))
    }

    static func data(_ s: SecretBytes) -> Data { s.withUnsafeBytes { Data($0) } }

    @Test func aVaultLivesInTheOwnBucketAndComesBackFromItsKitWithThisMacGone() async throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        let mac = try Mac(wire: f.wire)
        defer { mac.cleanUp() }
        let vaults = mac.vaults()
        let own = OwnBucketBacking.keepingID
        let uid = Uid.random()
        let kit = mac.kits.draft(for: uid)

        // Nothing is stored before the kit is confirmed, nor before the bucket is checked.
        await #expect(throws: DesktopVaultError.notReady(.recoveryKitNotSaved)) {
            _ = try await vaults.create(name: "Ledger", uid: uid, keeping: own)
        }
        #expect(await vaults.records().isEmpty && f.bucket.currentKeys.isEmpty)
        // A kit that names this vault but holds another seed doesn't confirm it.
        let stranger = RecoveryKit.document(seed: RecoverySeed.generate(), vaults: [.init(uid: uid)])
        #expect(throws: DesktopVaultError.kitUnreadable("its recovery seed isn't this vault's")) {
            try mac.kits.confirm(uid, readBack: stranger, savedIn: .file)
        }
        try mac.kits.confirm(uid, readBack: kit, savedIn: .file)
        await #expect(throws: DesktopVaultError.notReady(.storageNotChecked)) {
            _ = try await vaults.create(name: "Ledger", uid: uid, keeping: own)
        }
        // A creation refused at placing leaves nothing (no record, no key), and keeps the confirmed kit for another try.
        let left = await vaults.records()
        #expect(f.bucket.currentKeys.isEmpty && left.isEmpty)
        #expect(try VaultKeyStore(vaultItems: mac.items).versions(uid.base32) == nil)
        #expect(mac.kits.holdsAnything(of: uid.base32))
        await vaults.closeAll()

        // The bucket checked (its probe objects gone after), then the vault created there, kit first.
        let again = mac.vaults()
        let kit2 = mac.kits.draft(for: uid)
        try mac.kits.confirm(uid, readBack: kit2, savedIn: .onePassword)
        try await mac.backing.check(Self.bucket(f), for: uid.base32, scratch: mac.directory.appending(path: "probe"))
        #expect(f.bucket.currentKeys.isEmpty)
        let session = try await again.create(name: "Ledger", uid: uid, keeping: own)
        #expect(await session.status.state == .upToDate)
        try await #require(await session.openedVault()).perform { v throws(VaultError) in
            _ = try v.write(Data("ledger".utf8), parent: try v.rootUID(), name: "a.txt")
        }
        await session.noteChange()
        _ = await session.syncNow(force: true)
        #expect(!(await session.status.unpublished))
        let record = try #require(await again.records().first)
        #expect(record.keeping == own && record.immutableStore == true && record.kitSavedIn == .onePassword)
        // Finished: the envelope was read back from the bucket, so this Mac keeps no copy; nothing secret stays in memory.
        #expect(!record.creationUnfinished && record.published)
        #expect(!mac.kits.holdsAnything(of: uid.base32) && !mac.backing.holdsChecked(uid.base32))
        // The immutable layout: opaque objects and the versioned head, no names, no key paths; the seed is nowhere.
        #expect(f.bucket.currentKeys.allSatisfy { $0.hasPrefix("objects/") || $0 == "manifests/head" })
        #expect(f.endpoint.log.filter { $0.method == "PUT" && $0.key?.hasPrefix("objects/") == true }
            .allSatisfy { $0.headers["if-none-match"] == "*" })
        await again.closeAll()

        // This Mac is gone: its keychain, records, state and scratch; only the bucket and the kit remain.
        mac.cleanUp()
        let other = try Mac(wire: f.wire)
        defer { other.cleanUp() }
        let restored = other.vaults()
        let wrong = RecoveryKit.document(seed: RecoverySeed.generate(), vaults: [.init(uid: uid)])
        try other.backing.keepForRecovery(Self.bucket(f), uid: uid.base32)
        try other.kits.supply(wrong, from: .file)
        await #expect(throws: DesktopVaultError.kitOpensNoKey) {
            _ = try await restored.adopt(uid.base32, name: "Ledger", keeping: own)
        }
        #expect(try other.kits.supply(kit2, from: .file) == [uid.base32])
        let back = try await restored.adopt(uid.base32, name: "Ledger", keeping: own)
        let vault = try #require(await back.openedVault())
        let names = try await vault.perform { v throws(VaultError) in try v.list(try v.rootUID()).map(\.name) }
        #expect(names == ["a.txt"])
        let file = try #require(try await vault.perform { v throws(VaultError) in try v.list(try v.rootUID()).first })
        #expect(try await vault.perform { v throws(VaultError) in try v.readData(file.uid) } == Data("ledger".utf8))
        // It writes there as this Mac now, and its record says how it is kept.
        try await vault.perform { v throws(VaultError) in
            _ = try v.write(Data("more".utf8), parent: try v.rootUID(), name: "b.txt")
        }
        await back.noteChange()
        _ = await back.syncNow(force: true)
        #expect(!(await back.status.unpublished))
        let kept = try #require(await restored.records().first)
        #expect(kept.adopted && kept.keeping == own && kept.immutableStore == true && kept.kitSavedIn == .file)
        await restored.closeAll()
    }

    /// Worth: catches the kit's document drifting from the format vl-keykit and Desktop read.
    @Test func theKitIsTheRecoveryKitFormat() throws {
        let seed = RecoverySeed.generate(), uid = Uid.random()
        let doc = Self.data(RecoveryKit.document(seed: seed, vaults: [.init(uid: uid, originNodeID: "mac \"a\"", originVaultID: 42)]))
        let kit = try RecoveryKit(json: doc)
        #expect(kit.seed.x25519PublicKey() == seed.x25519PublicKey())
        #expect(kit.vaults.map(\.uid) == [uid] && kit.vault(uid)?.originNodeID == "mac \"a\"" && kit.vault(uid)?.originVaultID == 42)
        let object = try #require(try JSONSerialization.jsonObject(with: doc) as? [String: Any])
        #expect(Set(object.keys) == ["type", "v", "recovery_seed", "vaults"])
        let entry = try #require((object["vaults"] as? [[String: Any]])?.first)
        #expect(Set(entry.keys) == ["vault_uid", "attestation_public_keys", "origin"])
        #expect(try RecoveryKit(json: Self.data(RecoveryKit.document(seed: seed, vaults: []))).vaults.isEmpty)
    }
}

/// The provider check of the person's own bucket (``S3ProviderCheck``), against the in-memory S3 wire.
///
/// Worth: catches a bucket taken for a vault when the provider would let something overwrite what the vault stores
/// (conditions refused or ignored, no versions), a bucket already holding files, or a refused key read as anything else;
/// and probe objects left behind.
@Suite struct S3ProviderCheckTests {
    static func check(_ f: WireFixture, keyID: String = "AK1", pageSize: Int = 1000) throws(S3ProviderCheck.Refusal) {
        let c = RenewingCredentials(keyID: keyID, bucket: f.endpoint.name)
        try S3ProviderCheck.check(S3Store(credentials: c, scratch: f.scratch, bounds: .init(), transport: f.wire), pageSize: pageSize)
    }

    static func put(_ f: WireFixture, _ key: String) throws {
        _ = try Data("x".utf8).withUnsafeBytes { try f.bucket.put(key, $0, condition: .none) }
    }

    /// Worth: catches "empty" read from one page of current objects: an object past the first page, or one that lives on
    /// only as an older version behind a delete marker, makes the bucket not empty.
    @Test func emptyMeansEveryPageAndEveryVersion() throws {
        let paged = WireFixture(conditionalWrites: true)
        defer { paged.cleanUp() }
        for i in 0 ..< 12 { try Self.put(paged, ".vaulthalla/probe/\(String(format: "%02d", i))") }
        try Self.put(paged, "zz/after-the-first-pages")
        #expect(throws: S3ProviderCheck.Refusal.notEmpty) { try Self.check(paged, pageSize: 5) }
        #expect(paged.bucket.currentKeys.count == 13)  // nothing deleted from a bucket that isn't empty
        let pages = paged.endpoint.log.filter { $0.method == "GET" && $0.key == nil && $0.query["list-type"] == "2" }
        #expect(pages.count == 3 && pages.allSatisfy { $0.query["max-keys"] == "5" })

        let hidden = WireFixture(conditionalWrites: true)
        defer { hidden.cleanUp() }
        try Self.put(hidden, "objects/old")
        try hidden.bucket.remove("objects/old", versionID: nil)  // a delete marker over the only version
        #expect(hidden.bucket.currentKeys.isEmpty)
        #expect(throws: S3ProviderCheck.Refusal.notEmpty) { try Self.check(hidden) }
    }

    /// Worth: catches an interrupted earlier check's probe objects (current, older versions, delete markers) blocking
    /// the bucket for good, or being left behind.
    @Test func anEarlierChecksLeftoversAreCleanedUp() throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        for i in 0 ..< 4 { try Self.put(f, ".vaulthalla/probe/old\(i)") }
        try Self.put(f, ".vaulthalla/probe/old0")
        try f.bucket.remove(".vaulthalla/probe/old1", versionID: nil)
        try Self.check(f, pageSize: 2)
        #expect(f.bucket.currentKeys.isEmpty)
        #expect(try f.bucket.versions("", stopAt: nil, underPrefix: true).isEmpty)
    }

    @Test func aConditionalVersionedEmptyBucketIsUsableAndLeftEmpty() throws {
        let f = WireFixture(conditionalWrites: true)
        defer { f.cleanUp() }
        try Self.check(f)
        #expect(f.bucket.currentKeys.isEmpty)
        #expect(try f.bucket.versions(".vaulthalla/probe/", stopAt: nil, underPrefix: true).isEmpty)
        let log = f.endpoint.log
        #expect(log.contains { $0.isComplete && $0.headers["if-none-match"] == "*" })
        #expect(log.allSatisfy { $0.key.map { $0.hasPrefix(".vaulthalla/probe/") } ?? true })
    }

    @Test func refusals() throws {
        let unconditional = WireFixture()
        defer { unconditional.cleanUp() }
        #expect(throws: S3ProviderCheck.Refusal.conditionsUnsupported) { try Self.check(unconditional) }

        let refused = WireFixture(conditionalWrites: true)
        defer { refused.cleanUp() }
        #expect(throws: S3ProviderCheck.Refusal.keyRefused) { try Self.check(refused, keyID: "AK9") }

        let full = WireFixture(conditionalWrites: true)
        defer { full.cleanUp() }
        _ = try Data("x".utf8).withUnsafeBytes { try full.bucket.put("objects/a", $0, condition: .none) }
        #expect(throws: S3ProviderCheck.Refusal.notEmpty) { try Self.check(full) }

        let unversioned = WireFixture(versionLog: false, conditionalWrites: true)
        defer { unversioned.cleanUp() }
        #expect(throws: S3ProviderCheck.Refusal.noVersions) { try Self.check(unversioned) }
    }
}
