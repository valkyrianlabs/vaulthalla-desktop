import Foundation
import Testing
import VHContract
import VHCore
import VHLockbox
import VHOnePassword
@testable import VHNodes

/// An opened lockbox as a regular 1Password item: category, where each value goes, and the item that is sent.
@Suite struct LockboxOnePasswordTests {
    typealias Field = (label: String, kind: LockboxFieldKind)

    static func opened(_ fields: [Field], _ json: String, title: String = "Router admin") throws -> OpenedLockbox {
        var builder = LockboxTemplateBuilder(title: title, allowExtra: true, allowNote: true)
        for field in fields { builder.addField(label: field.label, kind: field.kind) }
        let template = try builder.build().template
        let payload = try LockboxPayload.parse(SecretBytes(Array(json.utf8)), template: template)
        return OpenedLockbox(lockbox: LockboxPresentationTests.lockbox("sealed", title: title), template: template,
                             payload: payload)
    }

    static func text(_ secret: SecretBytes?) -> String? {
        secret?.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
    }

    @Test func usernameAndPasswordMakeALogin() throws {
        let opened = try Self.opened(
            [("Email", .username), ("Password", .password), ("Admin page", .url), ("Backup login", .username),
             ("Old password", .password), ("Region", .text), ("Mirror", .url)],
            #"""
            {"v":1,"fields":{"email":"ada@example.com","password":"hunter2","admin_page":"https://r.example/admin",
             "backup_login":"bob","old_password":"hunter1","region":"eu","mirror":"https://m.example"},
             "extra":[{"label":"PIN","value":"1234"},{"label":"","value":"spare"}],"note":"Rotate monthly"}
            """#)
        let draft = LockboxOnePasswordDraft(opened)
        #expect(draft.category == .login)
        #expect(draft.defaultTitle == "Router admin")
        #expect(draft.entries.map(\.label) == ["Email", "Password", "Admin page", "Mirror", "Backup login",
                                               "Old password", "Region", "PIN", "Added field 2", "Note"])
        #expect(draft.entries.map(\.destination) == [
            .username, .password, .website, .website, .field(concealed: false), .field(concealed: true),
            .field(concealed: false), .field(concealed: true), .field(concealed: true), .notes,
        ])

        let item = draft.item(vaultID: "vault-1", title: "  ")
        #expect(item.vaultID == "vault-1" && item.title == "Router admin" && item.category == .login)
        #expect(item.fields.map(\.purpose) == [.username, .password, nil, nil, nil, nil, nil])
        #expect(item.fields.map(\.kind) == [.text, .concealed, .text, .concealed, .text, .concealed, .concealed])
        #expect(item.fields.allSatisfy { $0.section == nil })
        #expect(item.fields.map { Self.text($0.value) } == ["ada@example.com", "hunter2", "bob", "hunter1", "eu", "1234", "spare"])
        #expect(item.websites.map { Self.text($0.url) } == ["https://r.example/admin", "https://m.example"])
        #expect(item.websites.map(\.label) == ["Admin page", "Mirror"])
        #expect(Self.text(item.notes) == "Rotate monthly")
        #expect(draft.item(vaultID: "v", title: " Staging ").title == "Staging")
    }

    @Test func aSecretWithoutAPasswordMakesAnAPICredential() throws {
        let opened = try Self.opened(
            [("Key ID", .username), ("Secret key", .secret), ("Second key", .secret), ("Endpoint", .url)],
            #"{"v":1,"fields":{"key_id":"AKIA1","secret_key":"s3cr3t","second_key":"other","endpoint":"https://api.example"}}"#)
        let draft = LockboxOnePasswordDraft(opened)
        #expect(draft.category == .apiCredential)
        #expect(draft.entries.map(\.destination) == [.username, .credential, .field(concealed: true), .field(concealed: false)])
        let item = draft.item(vaultID: "v", title: "")
        #expect(item.fields.map(\.purpose) == [.username, .credential, nil, nil])
        #expect(item.fields.map(\.kind) == [.text, .concealed, .concealed, .url])
        #expect(item.websites.isEmpty && item.notes == nil)
    }

    @Test func anythingElseIsASecureNoteOfConcealedFields() throws {
        let opened = try Self.opened(
            [("Network", .text), ("Password", .password), ("Secret", .secret), ("Router", .url)],
            #"{"v":1,"fields":{"network":"Home","password":"wifi-pass","secret":"x","router":"http://192.168.1.1"},"note":"Guest too"}"#)
        let draft = LockboxOnePasswordDraft(opened)
        #expect(draft.category == .secureNote, "a password with a secret is no API credential, and no username")
        #expect(draft.entries.map(\.destination) == [.field(concealed: true), .field(concealed: true),
                                                     .field(concealed: true), .field(concealed: true), .notes])
        let item = draft.item(vaultID: "v", title: "")
        #expect(item.fields.allSatisfy { $0.kind == .concealed && $0.purpose == nil })
        #expect(item.websites.isEmpty && Self.text(item.notes) == "Guest too")
    }

    @Test func emptyAnswersAreLeftOutAndOnlyAUsernameIsNoLogin() throws {
        let opened = try Self.opened([("User", .username), ("Password", .password)],
                                     #"{"v":1,"fields":{"user":"admin","password":""},"note":""}"#)
        let draft = LockboxOnePasswordDraft(opened)
        #expect(draft.category == .secureNote)
        #expect(draft.entries.map(\.label) == ["User"])
        #expect(LockboxOnePasswordDraft(try Self.opened([("User", .username)], #"{"v":1}"#)).isEmpty)
    }

    @Test func aMultilineWebAddressStaysAField() throws {
        let opened = try Self.opened([("User", .username), ("Password", .password), ("Site", .url)],
                                     #"{"v":1,"fields":{"user":"a","password":"b","site":"https://a\nhttps://b"}}"#)
        let draft = LockboxOnePasswordDraft(opened)
        #expect(draft.entries.last?.destination == .field(concealed: false))
        #expect(draft.item(vaultID: "v", title: "").fields.last?.kind == .url)
    }

    @Test func labelsAndTitlesAreOneLine() throws {
        let opened = try Self.opened([("Password", .password)],
                                     #"{"v":1,"extra":[{"label":"Line\none\u0007","value":"v"}]}"#, title: "Router")
        let draft = LockboxOnePasswordDraft(opened)
        #expect(draft.entries.map(\.label) == ["Line one"])
        #expect(LockboxOnePasswordDraft.label(String(repeating: "x", count: 300), fallback: "").count == 200)
        #expect(draft.item(vaultID: "v", title: "A\tB").title == "A B")
    }

    @Test func thePreviewAndTheDraftNeverShowValues() throws {
        let opened = try Self.opened([("User", .username), ("Password", .password)],
                                     #"{"v":1,"fields":{"user":"admin-user","password":"hunter2-pass"}}"#)
        let draft = LockboxOnePasswordDraft(opened)
        let text = "\(draft) \(draft.entries) \(draft.item(vaultID: "v", title: ""))"
        #expect(!text.contains("admin-user") && !text.contains("hunter2-pass"))
    }
}

@Suite struct LockboxOnePasswordVaultChoiceTests {
    let vaults = [OnePasswordVaultSummary(id: "a", title: "Clients"), OnePasswordVaultSummary(id: "b", title: "Private"),
                  OnePasswordVaultSummary(id: "c", title: "Work")]

    @Test func theRememberedVaultWinsWhileItExists() {
        #expect(LockboxOnePasswordVaultChoice.initial(vaults, remembered: "c") == "c")
        #expect(LockboxOnePasswordVaultChoice.initial(vaults, remembered: "gone") == "b")
        #expect(LockboxOnePasswordVaultChoice.initial([vaults[0], vaults[2]], remembered: nil) == "a")
        #expect(LockboxOnePasswordVaultChoice.initial([], remembered: "a") == nil)
    }

    @Test func itIsRememberedPerAccount() throws {
        let defaults = try #require(UserDefaults(suiteName: "vh-lockbox-1p-\(UUID().uuidString)"))
        LockboxOnePasswordVaultChoice.remember("c", account: "Family", in: defaults)
        #expect(LockboxOnePasswordVaultChoice.remembered(account: " Family ", in: defaults) == "c")
        #expect(LockboxOnePasswordVaultChoice.remembered(account: "Work", in: defaults) == nil)
    }
}
