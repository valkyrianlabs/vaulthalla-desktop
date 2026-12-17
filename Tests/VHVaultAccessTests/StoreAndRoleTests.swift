import Foundation
import Testing
import VHCore
import VHVaultKeys
@testable import VHVaultAccess

/// An item store whose reads fail (a locked keychain), and whose writes are counted.
final class FailingItems: AccountItemStore, @unchecked Sendable {
    var writes = 0
    func read(_ name: String) throws -> Data? { throw AccountItemError.keychain(-25308) }
    func write(_ name: String, _ data: Data) throws { writes += 1 }
    func delete(_ name: String) throws { writes += 1 }
}

func document(_ json: String) -> Data { Data(json.utf8) }

/// The keychain item: round trip, damage, a newer version, and custom roles.
@Suite struct StoreAndRoleTests {
    /// Worth: what is saved reads back the same in a new process (a new AIAppGrants over the same item).
    @Test func theBookRoundTrips() throws {
        let items = MemoryAccountItemStore()
        let grants = memoryGrants(items)
        #expect(grants.state == .empty)
        let role = try grants.saveRole(id: nil, name: "Drafts", description: "Writes drafts",
                                       granted: ["vault.fs.directories.list", "vault.fs.files.upload"])
        try grants.setRole(.custom(role), for: .codex, on: vault)
        try grants.setOverrides([PathOverride(permission: "vault.fs.files.upload", glob: "/drafts/**", effect: .allow)],
                                for: .codex, on: vault)
        try grants.setRole(.basic("editor"), for: .claudeCode, on: "vault-2")

        let again = memoryGrants(items)
        #expect(again.state == grants.state)
        guard case .loaded(let book) = again.state else { Issue.record("not loaded"); return }
        #expect(book.roles.map(\.name) == ["Drafts"])
        #expect(book.grants.count == 2)
        let raw = try #require(try items.read(AccessStore.item))
        let header = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(header["format"] as? String == "vh.ai-access")
        #expect(header["version"] as? Int == 1)
        // The role is kept in the library's own role JSON.
        #expect(try RbacRole.from(json: book.roles[0].rbac).granted("vault.fs.files.upload"))
    }

    /// Worth: a damaged item refuses everything, says so, and is never written over by an edit; only the owner's
    /// explicit start over removes it.
    @Test func aDamagedItemDeniesAndIsNotOverwritten() throws {
        let items = MemoryAccountItemStore()
        let damaged = document("{\"format\":\"vh.ai-access\",\"version\":1,\"roles\":[],\"grants\":[{\"client\":\"codex\"}]}")
        try items.write(AccessStore.item, damaged)
        let grants = memoryGrants(items)
        guard case .damaged = grants.state else { Issue.record("\(grants.state)"); return }
        #expect(grants.state.problem?.contains("can't be read") == true)
        let decision = grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false)
        #expect(!decision.allowed && decision.reason == grants.state.problem)
        #expect(throws: AccessError.self) { try grants.setRole(.default, for: .codex, on: vault) }
        #expect(throws: AccessError.self) { try grants.saveRole(id: nil, name: "X", description: "", granted: []) }
        #expect(try items.read(AccessStore.item) == damaged)

        try grants.discardDamaged()
        #expect(grants.state == .empty)
        try grants.setRole(.default, for: .codex, on: vault)
        #expect(grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false).allowed)
    }

    /// Worth: not JSON, another format, two grants for one app on one vault: each is damage, and decides nothing.
    @Test(arguments: [
        "not json",
        "{\"format\":\"something-else\",\"version\":1,\"roles\":[],\"grants\":[]}",
        "{\"format\":\"vh.ai-access\",\"roles\":[],\"grants\":[]}",
        "{\"format\":\"vh.ai-access\",\"version\":1,\"roles\":[],\"grants\":[{\"client\":\"codex\",\"vault\":\"vault-1\",\"role\":{\"basic\":\"reader\"},\"overrides\":[],\"enabled\":true},{\"client\":\"codex\",\"vault\":\"vault-1\",\"role\":{\"basic\":\"editor\"},\"overrides\":[],\"enabled\":true}]}",
    ])
    func damageOfEveryKindDenies(_ text: String) throws {
        let items = MemoryAccountItemStore()
        try items.write(AccessStore.item, document(text))
        let grants = memoryGrants(items)
        guard case .damaged = grants.state else { Issue.record("\(grants.state)"); return }
        #expect(!grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false).allowed)
    }

    /// Worth: a newer version's item is refused and kept as it is: no edit and no start over touch it.
    @Test func aNewerVersionDeniesAndIsKept() throws {
        let items = MemoryAccountItemStore()
        let newer = document("{\"format\":\"vh.ai-access\",\"version\":2,\"anything\":[1,2,3]}")
        try items.write(AccessStore.item, newer)
        let grants = memoryGrants(items)
        #expect(grants.state == .newer(version: 2))
        #expect(grants.state.problem?.contains("newer version of Vaulthalla") == true)
        #expect(!grants.decide(.codex, .list, in: vault, path: "/", exists: true, isDirectory: true).allowed)
        #expect(throws: AccessError.self) { try grants.setRole(.default, for: .codex, on: vault) }
        #expect(throws: AccessError.changedElsewhere) { try grants.discardDamaged() }
        #expect(try items.read(AccessStore.item) == newer)
    }

    /// Worth: a keychain that doesn't answer refuses everything and is never written to.
    @Test func anUnreadableKeychainDeniesAndWritesNothing() throws {
        let items = FailingItems()
        let grants = AIAppGrants(store: AccessStore(items: items))
        guard case .unreadable = grants.state else { Issue.record("\(grants.state)"); return }
        #expect(!grants.decide(.codex, .list, in: vault, path: "/", exists: true, isDirectory: true).allowed)
        #expect(throws: AccessError.self) { try grants.setRole(.default, for: .codex, on: vault) }
        #expect(items.writes == 0)
    }

    /// Worth: a change made meanwhile elsewhere is never written over: the edit is refused and the item read again.
    @Test func aChangeMadeElsewhereIsNotOverwritten() throws {
        let items = MemoryAccountItemStore()
        let grants = memoryGrants(items)
        try grants.setRole(.default, for: .codex, on: vault)
        let other = memoryGrants(items)
        try other.setRole(.basic("editor"), for: .claudeCode, on: vault)
        // `grants` read the item before `other` changed it; its next edit reads again first, so it keeps both.
        try grants.setRole(.basic("guest"), for: .codex, on: vault)
        #expect(grants.grant(.claudeCode, vault)?.role == .basic("editor"))
        // A save expecting stale bytes is refused.
        let stale = try #require(try items.read(AccessStore.item))
        try other.setRole(nil, for: .claudeCode, on: vault)
        #expect(throws: AccessError.changedElsewhere) { try grants.store.save(AccessBook(), expecting: stale) }
    }

    /// Worth: a grant naming a role that's gone, a role that doesn't read, an unknown preset, or an override on a
    /// permission not offered here (all only through a damaged or foreign item) is refused, the rest still decide; a
    /// client this version doesn't know is kept and never matched.
    @Test func brokenGrantsAreRefusedOneByOne() throws {
        let items = MemoryAccountItemStore()
        let gone = UUID(), bad = UUID()
        let text = """
        {"format":"vh.ai-access","version":1,
         "roles":[{"id":"\(bad.uuidString)","name":"Bad","description":"","rbac":"{not a role","created":"2026-12-17T00:00:00Z","updated":"2026-12-17T00:00:00Z"}],
         "grants":[
          {"client":"codex","vault":"a","role":{"custom":"\(gone.uuidString)"},"overrides":[],"enabled":true},
          {"client":"codex","vault":"b","role":{"custom":"\(bad.uuidString)"},"overrides":[],"enabled":true},
          {"client":"codex","vault":"c","role":{"basic":"owner"},"overrides":[],"enabled":true},
          {"client":"codex","vault":"d","role":{"basic":"reader"},"overrides":[{"permission":"vault.roles.assign","glob":"/**","effect":"allow","enabled":true}],"enabled":true},
          {"client":"codex","vault":"e","role":{"basic":"reader"},"overrides":[],"enabled":true},
          {"client":"future-app","vault":"e","role":{"basic":"manager"},"overrides":[],"enabled":true}]}
        """
        try items.write(AccessStore.item, document(text))
        let grants = memoryGrants(items)
        guard case .loaded = grants.state else { Issue.record("\(grants.state)"); return }
        func read(_ v: String) -> AccessDecision {
            grants.decide(.codex, .download, in: v, path: "/x", exists: true, isDirectory: false)
        }
        #expect(read("a").reason == "Codex's role on this vault no longer exists, so its requests are refused.")
        #expect(!read("b").allowed && read("b").reason.contains("can't be read"))
        #expect(!read("c").allowed)
        #expect(!read("d").allowed && read("d").reason.contains("folder rules"))
        #expect(read("e").allowed)
        #expect(grants.roles().contains { $0.name == "Bad" } == false)
    }

    /// Worth: a custom role is saved once, used anywhere, and editing it changes every grant that uses it.
    @Test func editingACustomRoleChangesItsGrants() throws {
        let grants = memoryGrants()
        let id = try grants.saveRole(id: nil, name: "Lister", description: "", granted: ["vault.fs.directories.list"])
        try grants.setRole(.custom(id), for: .codex, on: "a")
        try grants.setRole(.custom(id), for: .claudeCode, on: "b")
        #expect(grants.state.book?.grants(using: .custom(id)).count == 2)
        #expect(!grants.decide(.codex, .download, in: "a", path: "/x", exists: true, isDirectory: false).allowed)

        try grants.saveRole(id: id, name: "Lister", description: "Reads too",
                            granted: ["vault.fs.directories.list", "vault.fs.files.download"])
        #expect(grants.decide(.codex, .download, in: "a", path: "/x", exists: true, isDirectory: false).allowed)
        #expect(grants.decide(.claudeCode, .download, in: "b", path: "/x", exists: true, isDirectory: false).allowed)
        #expect(grants.role(.custom(id))?.description == "Reads too")
        #expect(grants.roles().map(\.name).suffix(1) == ["Lister"])
    }

    /// Worth: names must be given and unique (basic roles' names included), and a permission not offered is refused.
    @Test func customRoleNamesAndPermissionsAreChecked() throws {
        let grants = memoryGrants()
        #expect(throws: AccessError.nameNeeded) { try grants.saveRole(id: nil, name: "  ", description: "", granted: []) }
        #expect(throws: AccessError.nameTaken("reader")) { try grants.saveRole(id: nil, name: "reader", description: "", granted: []) }
        #expect(throws: AccessError.notOffered("vault.sync.config.edit")) {
            try grants.saveRole(id: nil, name: "Sync", description: "", granted: ["vault.sync.config.edit"])
        }
        let id = try grants.saveRole(id: nil, name: "Mine", description: "", granted: [])
        #expect(throws: AccessError.nameTaken("mine")) { try grants.saveRole(id: nil, name: "mine", description: "", granted: []) }
        try grants.saveRole(id: id, name: "Mine", description: "same name, same role", granted: [])
    }

    /// Worth: deleting a role in use is refused unless the owner says where its grants go; never a silent wider role.
    @Test func deletingARoleInUseAsksWhereItsGrantsGo() throws {
        let grants = memoryGrants()
        let id = try grants.saveRole(id: nil, name: "Lister", description: "", granted: ["vault.fs.directories.list"])
        try grants.setRole(.custom(id), for: .codex, on: "a")
        try grants.setRole(.custom(id), for: .claudeCode, on: "b")
        #expect(throws: AccessError.roleInUse(count: 2)) { try grants.deleteRole(id) }
        #expect(grants.role(.custom(id)) != nil)

        try grants.deleteRole(id, grantsGo: .to(.basic("guest")))
        #expect(grants.grant(.codex, "a")?.role == .basic("guest"))
        #expect(grants.grant(.claudeCode, "b")?.role == .basic("guest"))

        let other = try grants.saveRole(id: nil, name: "Other", description: "", granted: [])
        try grants.setRole(.custom(other), for: .codex, on: "a")
        try grants.deleteRole(other, grantsGo: .removeAccess)
        #expect(grants.grant(.codex, "a") == nil)
        #expect(grants.grant(.claudeCode, "b") != nil)

        let unused = try grants.saveRole(id: nil, name: "Unused", description: "", granted: [])
        try grants.deleteRole(unused)
        #expect(throws: AccessError.noSuchRole) { try grants.deleteRole(unused) }
    }

    /// Worth: removing a vault from this Mac removes every grant on it, and only on it.
    @Test func removingAVaultRemovesItsGrants() throws {
        let grants = memoryGrants()
        try grants.setRole(.default, for: .codex, on: "a")
        try grants.setRole(.default, for: .claudeCode, on: "a")
        try grants.setRole(.default, for: .codex, on: "b")
        try grants.removeVault("a")
        #expect(grants.grant(.codex, "a") == nil && grants.grant(.claudeCode, "a") == nil)
        #expect(grants.grant(.codex, "b") != nil)
        try grants.removeVault("never-granted")
    }

    /// Worth: the app's store is the app-only keychain group when signed, the file keychain otherwise, under its own
    /// service: never a file or UserDefaults.
    @Test func theAppsStoreIsTheKeychain() throws {
        let store = AccessStore.standard()
        let items = try #require(store.items as? KeychainAccountItemStore)
        #expect(items.service == "sh.vaulthalla.app.ai-access")
        // `swift test` is unsigned: no entitlement, so the file keychain (never touched here).
        #expect(items.keychain == .fileBased)
    }
}
