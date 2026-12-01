import Foundation
import Testing
import VHCore
@testable import VHOnePassword

/// `vaults.list` and `item.create` against the Go helper's fake build (see FakeHelper).
@Suite(.enabled(if: FakeHelper.goAvailable, "needs a Go toolchain to build the helper's fake mode"), .timeLimit(.minutes(5)))
struct PlainItemTests {
    struct StoredField: Decodable, Sendable, Equatable {
        let id: String
        let title: String
        let section_id: String
        let type: String
        let value: String
    }

    struct StoredWebsite: Decodable, Sendable, Equatable {
        let url: String
        let label: String
    }

    struct StoredItem: Decodable, Sendable {
        let title: String
        let category: String
        let fields: [StoredField]
        let sections: [String: String]
        let websites: [StoredWebsite]
        let notes: String
        let tags: [String]
    }

    struct AddedVault: Decodable, Sendable { let vault_id: String }

    private static func secret(_ text: String) -> SecretBytes { SecretBytes(Array(text.utf8)) }

    private func addVault(_ helper: OnePasswordHelper, _ title: String) async throws -> String {
        try await helper.send(op: "fake.vault", as: AddedVault.self) { w in w.field("title", title) }.vault_id
    }

    private func stored(_ helper: OnePasswordHelper, vault: String, item: String) async throws -> StoredItem {
        try await helper.send(op: "fake.item", as: StoredItem.self) { w in
            w.field("vault_id", vault)
            w.field("item_id", item)
        }
    }

    @Test func listsVaultsByTitle() async throws {
        let helper = try FakeHelper.helper()
        defer { Task { await helper.close() } }
        try await helper.checkAccount("Cooper")
        let work = try await addVault(helper, "Work")
        let personal = try await addVault(helper, "Personal")
        #expect(try await helper.listVaults() == [
            OnePasswordVaultSummary(id: personal, title: "Personal"),
            OnePasswordVaultSummary(id: work, title: "Work"),
        ])
    }

    @Test func createsALoginWithNothingOfVaulthallas() async throws {
        let helper = try FakeHelper.helper()
        defer { Task { await helper.close() } }
        try await helper.checkAccount("Cooper")
        let vault = try await addVault(helper, "Personal")

        let created = try await helper.createItem(OnePasswordNewItem(
            vaultID: vault, title: "Staging admin \"eu\"", category: .login,
            fields: [
                .init(label: "Email", kind: .text, purpose: .username, value: Self.secret("ada@example.com")),
                .init(label: "Password", kind: .concealed, purpose: .password, value: Self.secret("pä55\nwörd")),
                .init(label: "Region", kind: .text, section: "Added by them", value: Self.secret("eu-1")),
            ],
            websites: [.init(url: Self.secret("https://staging.example.com"), label: "Admin")],
            notes: Self.secret("Rotate after go-live.")))
        #expect(created.vaultID == vault && created.category == "login" && !created.itemID.isEmpty)

        let item = try await stored(helper, vault: vault, item: created.itemID)
        #expect(item.title == "Staging admin \"eu\"" && item.category == "Login" && item.tags.isEmpty)
        #expect(item.fields == [
            StoredField(id: "username", title: "Email", section_id: "", type: "Text", value: "ada@example.com"),
            StoredField(id: "password", title: "Password", section_id: "", type: "Concealed", value: "pä55\nwörd"),
            StoredField(id: "field_1", title: "Region", section_id: "section_1", type: "Text", value: "eu-1"),
        ])
        #expect(item.sections == ["section_1": "Added by them"])
        #expect(item.websites == [StoredWebsite(url: "https://staging.example.com", label: "Admin")])
        #expect(item.notes == "Rotate after go-live.")

        let diagnostics = await helper.diagnostics.joined(separator: "\n")
        #expect(diagnostics.contains("op=item.create ok"))
        #expect(!diagnostics.contains("ada@example.com") && !diagnostics.contains("staging.example.com"))
    }

    @Test func refusalsComeBackTyped() async throws {
        let helper = try FakeHelper.helper()
        defer { Task { await helper.close() } }
        let note = OnePasswordNewItem(vaultID: "vault9999", title: "Wi-Fi", category: .secureNote,
                                      fields: [.init(label: "Password", kind: .concealed, value: Self.secret("s3cret-wifi"))])
        await expectRefusal(.noSession) { _ = try await helper.createItem(note) }
        try await helper.checkAccount("Cooper")
        await expectRefusal(.notFound) { _ = try await helper.createItem(note) }

        // Websites belong to logins only; the helper refuses without echoing the value.
        let vault = try await addVault(helper, "Personal")
        var wrong = note
        wrong.vaultID = vault
        wrong.websites = [.init(url: Self.secret("https://router.local"))]
        do {
            _ = try await helper.createItem(wrong)
            Issue.record("accepted websites on a secure note")
        } catch let OnePasswordHelperError.refused(code, message, _, detail) {
            #expect(code == .badRequest)
            #expect(!message.contains("router.local") && !(detail ?? "").contains("router.local"))
        }
    }

    private func expectRefusal(_ code: HelperErrorCode, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected \(code), got success")
        } catch let error as OnePasswordHelperError {
            #expect(error.code == code, "got \(error)")
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func descriptionsNeverShowValues() {
        let item = OnePasswordNewItem(vaultID: "v", title: "T", category: .login,
                                      fields: [.init(label: "Password", kind: .concealed, purpose: .password, value: Self.secret("hunter2"))],
                                      websites: [.init(url: Self.secret("https://x.example"))], notes: Self.secret("note text"))
        let text = "\(item) \(item.fields) \(item.websites)"
        #expect(!text.contains("hunter2") && !text.contains("x.example") && !text.contains("note text"))
    }
}
