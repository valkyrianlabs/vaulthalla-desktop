import Foundation
import Testing
import VHCore
import VHVaultKeys
@testable import VHVaultAccess

/// A fresh book in memory: no keychain, no files.
func memoryGrants(_ items: MemoryAccountItemStore = MemoryAccountItemStore()) -> AIAppGrants {
    AIAppGrants(store: AccessStore(items: items), now: { Date(timeIntervalSince1970: 1_800_000_000) })
}

let vault = "vault-1"

/// What each basic role lets an app do, decided by vl-rbac with only `own` set.
@Suite struct DecisionTests {
    /// What a preset allows on an existing file and an existing folder, per action. Written out by hand from the
    /// library's presets (stripped to the offered permissions) and its evaluator's action table.
    static let expected: [String: (file: Set<VaultAction>, folder: Set<VaultAction>)] = [
        "guest": ([.preview, .lookup], [.list, .lookup]),
        "reader": ([.preview, .download, .copy, .lookup], [.list, .download, .copy, .lookup]),
        "contributor": ([.preview, .upload, .download, .overwrite, .copy, .lookup],
                        [.list, .upload, .download, .touch, .link, .copy, .lookup]),
        "editor": ([.preview, .upload, .download, .overwrite, .rename, .move, .copy, .lookup],
                   [.list, .upload, .download, .touch, .link, .rename, .move, .copy, .lookup]),
        "manager": ([.preview, .upload, .download, .overwrite, .rename, .delete, .move, .copy, .lookup],
                    [.list, .upload, .download, .touch, .link, .rename, .delete, .move, .copy, .lookup]),
    ]

    /// Worth: pins every action's decision for every basic role on a file and a folder, sharing always refused.
    @Test(arguments: ["guest", "reader", "contributor", "editor", "manager"])
    func eachBasicRoleDecidesEveryAction(_ preset: String) throws {
        let grants = memoryGrants()
        try grants.setRole(.basic(preset), for: .codex, on: vault)
        let want = try #require(Self.expected[preset])
        for action in VaultAction.allCases {
            let file = grants.decide(.codex, action, in: vault, path: "/docs/a.txt", exists: true, isDirectory: false)
            let folder = grants.decide(.codex, action, in: vault, path: "/docs", exists: true, isDirectory: true)
            #expect(file.allowed == want.file.contains(action), "\(preset) \(action) file: \(file.reason)")
            #expect(folder.allowed == want.folder.contains(action), "\(preset) \(action) folder: \(folder.reason)")
        }
    }

    /// Worth: presets wider in the library (role management, sync, public sharing) decide here exactly as the offered
    /// preset they strip down to: a stored "full" never shares.
    @Test func widerPresetsDecideAsTheirStrippedSelves() throws {
        let grants = memoryGrants()
        try grants.setRole(.basic("full"), for: .codex, on: vault)
        try grants.setRole(.basic("manager"), for: .claudeCode, on: vault)
        for action in VaultAction.allCases {
            for (path, isDir) in [("/docs/a.txt", false), ("/docs", true)] {
                let full = grants.decide(.codex, action, in: vault, path: path, exists: true, isDirectory: isDir)
                let manager = grants.decide(.claudeCode, action, in: vault, path: path, exists: true, isDirectory: isDir)
                #expect(full.allowed == manager.allowed, "\(action) \(path)")
            }
        }
        #expect(!grants.decide(.codex, .sharePublic, in: vault, path: "/docs/a.txt", exists: true, isDirectory: false).allowed)
    }

    /// Worth: catches the hint vl-rbac's tree rules take to skip judging a whole folder entry by entry saying "no rule
    /// reaches here" where a folder rule does, which would let that rule go unread.
    @Test func rulesReachOnlyWhereAFolderRuleMayMatch() throws {
        let grants = memoryGrants()
        try grants.setRole(.basic("manager"), for: .codex, on: vault)
        #expect(!grants.rulesMayReach(.codex, in: vault, path: "/"))
        try grants.setOverrides([PathOverride(permission: "vault.fs.files.download", glob: "/work/private/**", effect: .deny)],
                                for: .codex, on: vault)
        #expect(grants.rulesMayReach(.codex, in: vault, path: "/"))
        #expect(grants.rulesMayReach(.codex, in: vault, path: "/work"))
        #expect(grants.rulesMayReach(.codex, in: vault, path: "/work/private/a"))
        #expect(!grants.rulesMayReach(.codex, in: vault, path: "/docs"))
        // No grant, or one turned off: nothing can be told, so every entry is judged on its own.
        #expect(grants.rulesMayReach(.claudeCode, in: vault, path: "/docs"))
    }

    /// Worth: giving access starts at Reader.
    @Test func accessStartsAtReader() throws {
        #expect(AccessRoleRef.default == .basic("reader"))
        let grants = memoryGrants()
        try grants.setRole(.default, for: .claudeDesktop, on: vault)
        #expect(grants.grant(.claudeDesktop, vault)?.role == .basic("reader"))
        #expect(grants.decide(.claudeDesktop, .download, in: vault, path: "/a", exists: true, isDirectory: false).allowed)
        #expect(!grants.decide(.claudeDesktop, .upload, in: vault, path: "/b", exists: false, isDirectory: nil).allowed)
    }

    /// Worth: every way to have no usable grant is a refusal, with the reason in words.
    @Test func noGrantNoRoleOrOffIsRefused() throws {
        let grants = memoryGrants()
        let none = grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false)
        #expect(!none.allowed && none.reason == "Codex has no access to this vault.")

        try grants.setRole(.default, for: .codex, on: vault)
        #expect(!grants.decide(.codex, .download, in: "other", path: "/a", exists: true, isDirectory: false).allowed)
        #expect(!grants.decide(.claudeCode, .download, in: vault, path: "/a", exists: true, isDirectory: false).allowed)

        try grants.setEnabled(false, for: .codex, on: vault)
        let off = grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false)
        #expect(!off.allowed && off.reason == "Codex's access to this vault is turned off.")
        try grants.setEnabled(true, for: .codex, on: vault)
        #expect(grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false).allowed)

        try grants.setRole(nil, for: .codex, on: vault)
        #expect(grants.grant(.codex, vault) == nil)
        #expect(!grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false).allowed)

        #expect(throws: AccessError.noSuchRole) { try grants.setRole(.basic("owner"), for: .codex, on: vault) }
        #expect(throws: AccessError.noSuchRole) { try grants.setRole(.custom(UUID()), for: .codex, on: vault) }
    }

    /// Worth: a refusal says why in plain words, and a missing target or the wrong kind of entry is refused too.
    @Test func refusalsSayWhy() throws {
        let grants = memoryGrants()
        try grants.setRole(.default, for: .codex, on: vault)
        let write = grants.decide(.codex, .upload, in: vault, path: "/new.txt", exists: false, isDirectory: nil)
        #expect(write.reason == "Codex's role on this vault, Reader, doesn't let it add files.")
        let read = grants.decide(.codex, .download, in: vault, path: "/a", exists: true, isDirectory: false)
        #expect(read.reason == "Allowed by Codex's role, Reader.")
        #expect(!grants.decide(.codex, .download, in: vault, path: "/gone", exists: false, isDirectory: false).allowed)
        #expect(!grants.decide(.codex, .list, in: vault, path: "/a.txt", exists: true, isDirectory: false).allowed)
    }

    /// Worth: overrides decide where they match (deny wins over the role, allow over a missing permission), a disabled
    /// one doesn't apply, and listing leaves out what an app may not see.
    @Test func overridesDecideWhereTheyMatch() throws {
        let grants = memoryGrants()
        try grants.setRole(.default, for: .codex, on: vault)
        try grants.setOverrides([
            PathOverride(permission: "vault.fs.files.download", glob: "/private/**", effect: .deny),
            PathOverride(permission: "vault.fs.files.preview", glob: "/private/**", effect: .deny),
            PathOverride(permission: "vault.fs.files.upload", glob: "/inbox/**", effect: .allow),
            PathOverride(permission: "vault.fs.files.delete", glob: "/**", effect: .allow, enabled: false),
        ], for: .codex, on: vault)

        let secret = grants.decide(.codex, .download, in: vault, path: "/private/a.txt", exists: true, isDirectory: false)
        #expect(!secret.allowed && secret.override == "/private/**")
        #expect(secret.reason == "A folder rule for /private/** doesn't let Codex read files there.")
        #expect(grants.decide(.codex, .download, in: vault, path: "/public/a.txt", exists: true, isDirectory: false).allowed)
        let inbox = grants.decide(.codex, .upload, in: vault, path: "/inbox/new.txt", exists: false, isDirectory: nil)
        #expect(inbox.allowed && inbox.override == "/inbox/**")
        #expect(!grants.decide(.codex, .upload, in: vault, path: "/new.txt", exists: false, isDirectory: nil).allowed)
        #expect(!grants.decide(.codex, .delete, in: vault, path: "/a.txt", exists: true, isDirectory: false).allowed)

        struct Entry { var path: String; var folder: Bool }
        let listing = grants.visible(.codex, in: vault, directory: "/private",
                                     entries: [Entry(path: "/private/a.txt", folder: false), Entry(path: "/private/sub", folder: true)],
                                     path: \.path, isDirectory: \.folder)
        #expect(listing.refusal == nil)
        // The library's Lookup: the file is hidden (no preview, no read there), and so is the folder (the preview
        // override matches a Lookup there too). Outside the rule, everything shows.
        #expect(listing.entries.isEmpty)
        let root = grants.visible(.codex, in: vault, directory: "/",
                                  entries: [Entry(path: "/notes.txt", folder: false), Entry(path: "/private", folder: true)],
                                  path: \.path, isDirectory: \.folder)
        #expect(root.entries.map(\.path) == ["/notes.txt", "/private"])
        let other = grants.visible(.claudeCode, in: vault, directory: "/", entries: [Entry(path: "/a", folder: false)],
                                   path: \.path, isDirectory: \.folder)
        #expect(other.entries.isEmpty && other.refusal == "Claude Code has no access to this vault.")
    }

    /// Worth: overrides are checked by the library before they are kept: an invalid glob, a permission not offered
    /// here, or one a path can't scope is refused and nothing changes.
    @Test func badOverridesAreRefused() throws {
        let grants = memoryGrants()
        try grants.setRole(.default, for: .codex, on: vault)
        #expect(throws: AccessError.self) {
            try grants.setOverrides([PathOverride(permission: "vault.fs.files.download", glob: "private", effect: .deny)],
                                    for: .codex, on: vault)
        }
        #expect(throws: AccessError.notOffered("vault.fs.files.share.public")) {
            try grants.setOverrides([PathOverride(permission: "vault.fs.files.share.public", glob: "/**", effect: .allow)],
                                    for: .codex, on: vault)
        }
        #expect(throws: AccessError.notOffered("vault.roles.assign")) {
            try grants.setOverrides([PathOverride(permission: "vault.roles.assign", glob: "/**", effect: .allow)],
                                    for: .codex, on: vault)
        }
        #expect(grants.grant(.codex, vault)?.overrides == [])
    }

    /// Worth: a Mac stores "Café" composed or decomposed, and the library matches bytes: a deny rule applies whichever
    /// way the rule and the folder are spelled.
    @Test(arguments: [("/Caf\u{E9}", "/Cafe\u{301}"), ("/Cafe\u{301}", "/Caf\u{E9}"), ("/Caf\u{E9}", "/Caf\u{E9}")])
    func aDenyRuleAppliesToEitherSpellingOfAName(_ rule: String, _ folder: String) throws {
        let grants = memoryGrants()
        try grants.setRole(.default, for: .codex, on: vault)
        try grants.setOverrides([PathOverride(permission: "vault.fs.files.download", glob: rule + "/**", effect: .deny)],
                                for: .codex, on: vault)
        let inside = grants.decide(.codex, .download, in: vault, path: folder + "/a.txt", exists: true, isDirectory: false)
        #expect(!inside.allowed, "\(inside.reason)")
        #expect(grants.decide(.codex, .download, in: vault, path: "/Cafe/a.txt", exists: true, isDirectory: false).allowed)
        #expect(try Rbac.glob(rule + "/*", matches: folder + "/a.txt"))
    }
}
