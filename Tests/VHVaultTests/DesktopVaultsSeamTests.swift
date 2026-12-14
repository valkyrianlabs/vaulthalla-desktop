import Foundation
import Testing
import VHCore
import VHRecovery
@testable import VHVault
import VHVaultEngine
import VHVaultKeys

/// This Mac's vaults through the two protocols of design/lite-node.md, step 4, with no Vaulthalla Cloud anywhere: a
/// backing over a local directory (#176's `LocalOpaqueStore`) and a custodian holding a recovery seed, both fakes of
/// this file. The cloud's own implementations are tested against `FakeDeviceCloud` (VHCloudTests).
///
/// Worth: catches the lifecycle reaching past its seams: creating, listing, opening, recovering and releasing a vault
/// must need nothing but a backing and a custodian, and this Mac's own records must list what it holds.
@Suite struct DesktopVaultsSeamTests {
    /// A local directory per vault, always reachable.
    final class LocalBacking: DesktopVaultBacking, @unchecked Sendable {
        let root: URL
        let lock = NSLock()
        var placed: [String] = []
        var released: [String] = []

        init(root: URL) { self.root = root }

        func readiness() async -> DesktopVaultReadiness { .ready }
        func writerID(for uid: String, recorded: String?) async throws(DesktopVaultError) -> String { recorded ?? "this-mac" }
        func place(_ uid: String, progress: @escaping @Sendable (DesktopVaultCreationStep) -> Void) async throws(DesktopVaultError) {
            lock.withLock { placed.append(uid) }
        }

        func connect(_ uid: String, writer: String, scratch: URL) throws(DesktopVaultError) -> DesktopVaultConnection {
            do {
                return DesktopVaultConnection(link: Link(), store: try LocalOpaqueStore(directory: root.appending(path: uid)))
            } catch {
                throw .vault(VaultError(local: "store", String(describing: error)))
            }
        }

        func placedHere() async throws(DesktopVaultError) -> [String] { lock.withLock { placed } }
        func release(_ uid: String) async throws(DesktopVaultError) { lock.withLock { released.append(uid) } }

        final class Link: DesktopVaultLink, @unchecked Sendable {
            var stopped = false
            func run() async {}
            func advance() async {}
            func standing() async -> DesktopVaultSession.Standing { .init(reach: stopped ? .stopped(.released) : .inForce) }
            func refused() async {}
            func stopHolding() async throws(DesktopVaultError) { stopped = true }
        }
    }

    /// A recovery seed this Mac doesn't keep with the vault: KEV1 envelopes to it, recorded in memory.
    final class SeedCustody: DesktopVaultRecoveryCustody, @unchecked Sendable {
        let seed = RecoverySeed.generate()
        let lock = NSLock()
        var recorded: [String: [UInt32: Data]] = [:]
        var names: [String: String] = [:]

        func readiness() async -> DesktopVaultReadiness { .ready }
        func envelope(_ uid: Uid, version: UInt32, key: SecretBytes) async throws(DesktopVaultError) -> Data {
            do {
                return try KEV1.wrap(vaultKey: key, suite: .x25519, keyVersion: version, vaultUid: uid,
                                     recipientPublicKey: seed.x25519PublicKey())
            } catch {
                throw .keys(String(describing: error))
            }
        }

        func record(_ uid: String, envelopes: [Data], versions: [UInt32], keys: VaultKeyStore, writer: String)
            async throws(DesktopVaultError)
        {
            lock.withLock { recorded[uid] = Dictionary(uniqueKeysWithValues: zip(versions, envelopes)) }
        }

        func reattest(_ uid: String, keys: VaultKeyStore, writer: String) async {}

        func recover(_ uid: String) async throws(DesktopVaultError) -> DesktopVaultRecoveredKeys {
            guard let wire = Uid(base32: uid), let envelopes = lock.withLock({ recorded[uid] }) else { throw .noKeyForVault }
            var keys: [UInt32: SecretBytes] = [:]
            for (version, envelope) in envelopes {
                keys[version] = try? KEV1.unwrap(envelope, recipient: seed.recipient(), vaultUid: wire).key
            }
            return DesktopVaultRecoveredKeys(keys: keys, envelopes: envelopes)
        }

        func sendName(_ name: String, of uid: String, sentFor generation: UInt32?) async throws -> UInt32? {
            lock.withLock { names[uid] = name }
            return generation == 1 ? nil : 1
        }
    }

    struct Mac {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vh-seam-\(UUID().uuidString)")
        let items: VaultItems
        let backing: LocalBacking
        let custody = SeedCustody()

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let lease = CredentialLease(forRegistry: directory.appending(path: "nodes.json"), holder: "test")
            try lease.acquire()
            items = VaultItems(shared: LeasedAccountItems(items: MemoryAccountItemStore(), lease: lease))
            backing = LocalBacking(root: directory.appending(path: "backing"))
        }

        func vaults() -> DesktopVaults {
            var sync = DesktopVaultSession.Settings()
            sync.automatic = false
            sync.stateWrites = .unflushed
            return DesktopVaults(backing: backing, custody: custody, vaultItems: items,
                                 container: directory.appending(path: "container"), syncSettings: sync, storageWait: 0)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test func aVaultLivesThroughItsSeamsAlone() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let vaults = mac.vaults()
        let steps = StepLog()
        let session = try await vaults.create(name: "Private") { steps.add($0) }
        let uid = session.uid
        #expect(steps.all.first == .makingKey && steps.all.contains(.publishing) && steps.all.last == .done)
        // Recoverable before anything was stored, placed on the backing, named for the custodian.
        #expect(mac.custody.recorded[uid]?[1] != nil && mac.backing.placed == [uid] && mac.custody.names[uid] == "Private")
        #expect(await session.status.state == .upToDate)

        // A file, published to the local directory (the handle let go of after, as the app does: it holds the state lock).
        try await #require(await session.openedVault()).perform { v throws(VaultError) in
            _ = try v.write(Data("ledger".utf8), parent: try v.rootUID(), name: "a.txt")
        }
        await session.noteChange()
        await session.syncNow(force: true)
        let synced = await session.status
        #expect(synced.state == .upToDate && !synced.unpublished)

        // This Mac's own records list it, and a relaunch opens it from them.
        await vaults.closeAll()
        let again = mac.vaults()
        #expect(await again.records().map(\.uid) == [uid])
        #expect(await again.openHeld().isEmpty)
        let reopened = try #require(await again.session(uid))
        let tree = try #require(await reopened.openedVault())
        let names = try await tree.perform { v throws(VaultError) in try v.list(try v.rootUID()).map(\.name) }
        #expect(names == ["a.txt"])

        // The custodian gives the key back as this Mac made it.
        let recovered = try await mac.custody.recover(uid)
        let held = try #require(try VaultKeyStore(vaultItems: mac.items).withKey(uid, version: 1) { Data($0) })
        #expect(recovered.keys[1]?.withUnsafeBytes { Data($0) } == held)

        // Stopping holding it goes through its link; the record stays, released.
        try await again.stopHolding(uid)
        #expect(await again.records().first?.hold == .released)
        #expect(await again.session(uid) == nil)
        await again.closeAll()
    }

    /// Worth: catches two sessions of one vault (two engines on one state file) when the app's launch and a refresh
    /// open the vaults it holds at the same time.
    @Test func overlappingOpensShareOneSession() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let uid = try await mac.vaults().create(name: "Once").uid
        for _ in 0 ..< 20 {
            let vaults = mac.vaults()
            async let first = vaults.open(uid)
            async let second = vaults.open(uid)
            async let held = vaults.openHeld()
            let (a, b) = try await (first, second)
            let failed = await held
            let kept = await vaults.session(uid)
            #expect(failed.isEmpty && a === b && kept === a)
            await vaults.closeAll()
        }
    }

    final class StepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [DesktopVaultCreationStep] = []
        func add(_ s: DesktopVaultCreationStep) { lock.withLock { steps.append(s) } }
        var all: [DesktopVaultCreationStep] { lock.withLock { steps } }
    }
}
