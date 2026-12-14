import Foundation
import Testing
import VHRecovery
@testable import VHVaultEngine

/// The actual Desktop engine against the two storage semantics in #152. A host needs to preserve the
/// mapping from a logical file to its immutable generations, including on a Mac with no previous state.
@Suite struct OpaqueStoreCompatibilityTests {
    @Test(arguments: [false, true])
    func coldRecoveryWithHistory(versionLog: Bool) throws {
        let f = Fixture(versionLog: versionLog)
        defer { f.cleanUp() }
        let vault = try f.created()
        let original = content(150_001)
        let updated = content(158_002, seed: 31)
        let path = "private-archive-\(UUID().uuidString).jpg"
        let file = try vault.write(original, parent: vault.rootUID(), name: path).entry
        let first = try vault.publish()
        let secondFile = try vault.write(updated, uid: file.uid, expectedGeneration: file.generation).entry
        let second = try vault.publish()
        #expect(second.epoch == first.epoch + 1)
        #expect(first.rootSHA256 != second.rootSHA256)
        #expect(file.uid == secondFile.uid)
        #expect(file.generation != secondFile.generation)
        let contentKeys = f.bucket.currentKeys.filter { $0.hasPrefix("o/") }
        #expect(Array(contentKeys) == ["o/" + file.uid])
        let firstVersion = try #require(file.versionID)
        let secondVersion = try #require(secondFile.versionID)
        #expect(firstVersion != secondVersion)
        for key in f.bucket.currentKeys {
            #expect(!key.contains(path))
            let body = try f.bucket.get(key, versionID: nil).bytes
            #expect(body.range(of: Data(path.utf8)) == nil)
        }

        // Recover using only the ciphertext and recovery seed. Neither the vault key nor the
        // original state file is handed to this second engine.
        let keyPath = try #require(f.bucket.currentKeys.first { $0.hasPrefix(".vaulthalla/key/") })
        let envelope = try f.bucket.get(keyPath, versionID: nil).bytes
        #expect(keyPath == ".vaulthalla/key/" + KEV1.kid(envelope))
        let seed = try RecoverySeed(text: f.recipient.text())
        let unwrapped = try KEV1.unwrap(envelope, recipient: seed.recipient(), vaultUid: f.uid)
        let keys = MemoryVaultKeys([unwrapped.keyVersion: unwrapped.key], current: unwrapped.keyVersion)
        let cold = try Vault.open(uid: f.uid, store: f.bucket, keys: keys,
                                  stateURL: f.directory.appending(path: "new-mac"), nodeID: "mac-b",
                                  stateWrites: .unflushed, now: f.clock.tick)
        #expect(cold.info.anchor == .reanchored)
        #expect(!cold.info.freshnessVerified)
        #expect(cold.info.rootSHA256 == second.rootSHA256)
        #expect(try cold.vault.readData(file.uid) == updated)
        #expect(try cold.vault.readData(file.uid, versionID: firstVersion) == original)
    }

    @Test(arguments: [false, true])
    func copyHistoryToImmutableStore(versionLog: Bool) throws {
        let f = Fixture(versionLog: versionLog)
        defer { f.cleanUp() }
        let vault = try f.created()
        let original = content(1_102_345)
        let updated = content(157, seed: 19)
        let file = try vault.write(original, parent: vault.rootUID(), name: "private.jpg").entry
        _ = try vault.publish()
        _ = try vault.write(updated, uid: file.uid, expectedGeneration: file.generation)
        let directory = f.directory.appending(path: "immutable")
        let target = try LocalOpaqueStore(directory: directory)
        #expect(throws: VaultError.self) { try vault.copyToImmutable(target) }
        let old = try vault.publish()
        let checkpoint = try vault.copyToImmutable(target)
        #expect(checkpoint.epoch == old.epoch + 1)
        #expect(throws: VaultError.self) { try vault.copyToImmutable(target) }
        #expect(try vault.readData(file.uid, versionID: file.versionID) == original)
        let layout = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(layout) == ["manifests", "objects"])
        let generations = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "manifests").path)
        #expect(generations == [String(checkpoint.epoch)])
        let reopened = try LocalOpaqueStore(directory: directory)
        let objects = try reopened.list(prefix: "objects/")
        #expect(objects.count >= 4)
        var envelopes = [Data]()
        for object in objects where object.size < 4096 {
            let body = try reopened.get(object.key, versionID: nil).bytes
            if let header = try? KEV1.inspect(body), header.vaultUid == f.uid {
                #expect(object.key == "objects/" + KEV1.kid(body))
                envelopes.append(body)
            }
        }
        let envelope = try #require(envelopes.first)
        let seed = try RecoverySeed(text: f.recipient.text())
        let recovered = try KEV1.unwrap(envelope, recipient: seed.recipient(), vaultUid: f.uid)
        let keys = MemoryVaultKeys([recovered.keyVersion: recovered.key], current: recovered.keyVersion)
        let cold = try checkpoint.openVerifiedCopy(store: reopened, recoveredKeys: keys,
                                                   stateURL: f.directory.appending(path: "recovered"), nodeID: "mac-b")
        #expect(try cold.readData(file.uid) == updated)
        let current = try #require(try cold.stat(file.uid))
        let historical = try #require(current.versions.first { $0.generation == file.generation })
        #expect(objects.contains { $0.key == "objects/" + historical.versionID })
        #expect(try cold.readData(file.uid, versionID: historical.versionID) == original)
        #expect(throws: VaultError.self) { try cold.join() }
    }

    @Test func localVaultWithoutAnAccount() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let directory = f.directory.appending(path: "local")
        let store = try LocalOpaqueStore(directory: directory)
        let opened = try Vault.open(uid: f.uid, store: store, keys: f.keys, stateURL: f.stateURL,
                                    nodeID: "mac-a", createName: "Private", stateWrites: .unflushed, now: f.clock.tick)
        let vault = opened.vault
        try vault.addKey(version: 1, key: f.key, envelopes: [try f.envelope()])
        let bytes = content(70001)
        let file = try vault.write(bytes, parent: vault.rootUID(), name: "confidential.jpg").entry
        let first = try vault.publish()
        let stale = try #require(try store.head(".vaulthalla/root").etag)
        let latest = content(71)
        _ = try vault.write(latest, uid: file.uid, expectedGeneration: file.generation)
        let second = try vault.publish()
        #expect(second.epoch == first.epoch + 1)
        let other = try LocalOpaqueStore(directory: directory)
        let key = "objects/" + (try #require(file.versionID))
        let sealed = try other.get(key, versionID: nil).bytes
        #expect(sealed.range(of: bytes) == nil)
        _ = try sealed.withUnsafeBytes { try other.put(key, $0, condition: .ifAbsent) }
        #expect(throws: StoreError.preconditionFailed) {
            try Data(repeating: 1, count: sealed.count).withUnsafeBytes { try other.put(key, $0, condition: .ifAbsent) }
        }
        #expect(throws: StoreError.preconditionFailed) {
            try sealed.withUnsafeBytes { try other.put("manifests/3", $0, condition: .ifMatch(stale)) }
        }
        let current = try #require(try other.head(".vaulthalla/root").etag)
        #expect(throws: StoreError.preconditionFailed) {
            try sealed.withUnsafeBytes { try other.put("manifests/4", $0, condition: .ifMatch(current)) }
        }
        #expect(throws: StoreError.self) { try other.get("objects/../manifests/1", versionID: nil) }
        #expect(try vault.readData(file.uid) == latest)
        #expect(try vault.readData(file.uid, versionID: file.versionID) == bytes)
        let path = directory.appending(path: key)
        var damaged = sealed
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: path)
        #expect(throws: VaultError.self) { try vault.readData(file.uid, versionID: file.versionID) }
        // Simulate a host serving an older, authentic root to an anchored Desktop.
        try FileManager.default.moveItem(at: directory.appending(path: "manifests/2"),
                                         to: f.directory.appending(path: "withheld"))
        #expect(throws: VaultError.self) { try vault.refresh() }
    }

    @Test func conditionalProviderUsesImmutableUploadsAndNativeRootVersions() throws {
        let f = Fixture()
        let provider = WireFixture(conditionalWrites: true)
        defer { f.cleanUp(); provider.cleanUp() }
        let store = S3Store(credentials: provider.credentials, scratch: provider.scratch, bounds: .init(),
                            multipart: WireFixture.small, persistence: .immutableConditional, transport: provider.wire)
        let source = try f.created()
        let original = content(7001)
        let file = try source.write(original, parent: source.rootUID(), name: "hidden.txt").entry
        _ = try source.publish()
        let copied = try source.copyToImmutable(store)
        let reopened = try Vault.open(uid: f.uid, store: store, keys: f.keys, stateURL: f.directory.appending(path: "copy"),
                                      nodeID: "mac-a", stateWrites: .unflushed, now: f.clock.tick)
        #expect(reopened.info.rootSHA256 == copied.rootSHA256)
        let first = try #require(try reopened.vault.stat(file.uid))
        let new = content(50)
        _ = try reopened.vault.write(new, uid: file.uid, expectedGeneration: file.generation)
        let next = try reopened.vault.publish()
        #expect(next.epoch == copied.epoch + 1)
        #expect(try reopened.vault.readData(file.uid) == new)
        #expect(try reopened.vault.readData(file.uid, versionID: first.versionID) == original)
        let log = provider.endpoint.log
        let commits = log.filter { $0.method == "PUT" && $0.key == "manifests/head" }
        try #require(commits.count == 2)
        #expect(commits[0].headers["if-none-match"] == "*")
        #expect(commits[1].headers["if-match"] != nil)
        #expect(log.contains { $0.isComplete && $0.headers["if-none-match"] == "*" })
        #expect(log.allSatisfy { !($0.key?.contains("hidden.txt") ?? false) })
        #expect(try store.versions(".vaulthalla/root", stopAt: nil, underPrefix: false).count == 2)
        for size in [150, 6200] {
            let key = "objects/" + Uid.random().base32
            let bytes = content(size)
            _ = try provider.send(bytes, key: key, to: store)
            _ = try provider.send(bytes, key: key, to: store)
            #expect(throws: StoreError.preconditionFailed) {
                try provider.send(content(size, seed: 52), key: key, to: store)
            }
            #expect(try store.get(key, versionID: nil).bytes == bytes)
            #expect(try store.versions(key, stopAt: nil, underPrefix: false).count == 1)
        }
    }

    @Test func aMissingRetiredKeyBlocksCutoverEvenWithAReadableCurrentRoot() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let keys = f.keys
        let source = try Vault.open(uid: f.uid, store: f.bucket, keys: keys, stateURL: f.stateURL, nodeID: "mac-a",
                                    createName: "history", stateWrites: .unflushed, now: f.clock.tick).vault
        try source.addKey(version: 1, key: f.key, envelopes: [try f.envelope()])
        let original = content(52)
        let file = try source.write(original, parent: source.rootUID(), name: "previous").entry
        _ = try source.publish()
        let second = newVaultKey()
        keys.add(second, version: 2)
        let envelope = try KEV1.wrap(vaultKey: second, suite: .x25519, keyVersion: 2, vaultUid: f.uid,
                                     recipientPublicKey: f.recipient.x25519PublicKey())
        try source.addKey(version: 2, key: second, envelopes: [envelope])
        _ = try source.write(content(330), uid: file.uid, expectedGeneration: file.generation)
        try source.trashEntry(file.uid)
        _ = try source.publish()
        let target = try LocalOpaqueStore(directory: f.directory.appending(path: "target"))
        let checkpoint = try source.copyToImmutable(target)
        let latestOnly = MemoryVaultKeys([2: second], current: 2)
        #expect(throws: VaultError.self) {
            try checkpoint.openVerifiedCopy(store: target, recoveredKeys: latestOnly,
                                            stateURL: f.directory.appending(path: "incomplete"), nodeID: "mac-b")
        }
        let copy = try checkpoint.openVerifiedCopy(store: target, recoveredKeys: keys,
                                                   stateURL: f.directory.appending(path: "complete"), nodeID: "mac-b")
        let trashed = try #require(try copy.trash().first)
        let old = try #require(trashed.versions.first { $0.keyVersion == 1 })
        #expect(try copy.readData(trashed.uid, versionID: old.versionID) == original)
        #expect(try source.readData(file.uid, versionID: file.versionID) == original)
    }

    @Test func conditionalStoreNeverFallsBackToPlainWrites() throws {
        let f = Fixture()
        let unsupported = WireFixture()
        defer { f.cleanUp(); unsupported.cleanUp() }
        let store = S3Store(credentials: unsupported.credentials, scratch: unsupported.scratch, bounds: .init(),
                            persistence: .immutableConditional, transport: unsupported.wire)
        let source = try f.created()
        _ = try source.publish()
        #expect(throws: VaultError.self) { try source.copyToImmutable(store) }
        #expect(unsupported.bucket.currentKeys.isEmpty)
        #expect(unsupported.endpoint.log.filter { $0.method == "PUT" }.allSatisfy { $0.headers["if-none-match"] == "*" })
    }
}
