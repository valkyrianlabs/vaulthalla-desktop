import Foundation
import Testing
import VHCore
@testable import VHOnePassword

/// `vaults.list` and `item.create` against the in-memory helper (FakeHelper.swift): the request lines the client
/// writes and the results it decodes. How the helper lays the item out in 1Password is the helper's `go test`.
@Suite struct PlainItemTests {
    private static func secret(_ text: String) -> SecretBytes { SecretBytes(Array(text.utf8)) }
    private static func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    private static func make() async throws -> (FakeHelperHost, OnePasswordHelper) {
        let host = FakeHelperHost()
        let helper = host.client()
        try await helper.checkAccount("Cooper")
        return (host, helper)
    }

    /// Worth: catches vaults.list sending params the helper's strict decoder refuses, or the client reordering or dropping the vaults it gets back.
    @Test func listsVaultsAsTheHelperSendsThem() async throws {
        let (host, helper) = try await Self.make()
        host.on("vaults.list") { _ in
            .result(#"{"vaults":[{"vault_id":"b","title":"Personal"},{"vault_id":"a","title":"Work"}]}"#)
        }
        #expect(try await helper.listVaults() == [
            OnePasswordVaultSummary(id: "b", title: "Personal"),
            OnePasswordVaultSummary(id: "a", title: "Work"),
        ])
        let request = try #require(host.requests("vaults.list").first)
        #expect((request.object?["params"] as? [String: Any])?.isEmpty == true, "params is an empty object")
    }

    /// Worth: catches an item.create field named differently, a value sent as plain text instead of base64 (values never appear in the line), or a label/section/purpose/website dropped.
    @Test func createItemSendsEveryPartAndDecodesTheResult() async throws {
        let (host, helper) = try await Self.make()
        host.on("item.create") { _ in
            .result(#"{"item_id":"it1","vault_id":"v1","title":"Staging admin \"eu\"","category":"login"}"#)
        }
        let created = try await helper.createItem(OnePasswordNewItem(
            vaultID: "v1", title: "Staging admin \"eu\"", category: .login,
            fields: [
                .init(label: "Email", kind: .text, purpose: .username, value: Self.secret("ada@example.com")),
                .init(label: "Password", kind: .concealed, purpose: .password, value: Self.secret("pä55\nwörd")),
                .init(label: "Region", kind: .text, section: "Added by them", value: Self.secret("eu-1")),
            ],
            websites: [.init(url: Self.secret("https://staging.example.com"), label: "Admin")],
            notes: Self.secret("Rotate after go-live.")))
        #expect(created == OnePasswordCreatedItem(itemID: "it1", vaultID: "v1", title: "Staging admin \"eu\"", category: "login"))

        let request = try #require(host.requests("item.create").first)
        for value in ["ada@example.com", "eu-1", "staging.example.com", "Rotate after"] {
            #expect(!request.text.contains(value), "\(value) travels only as base64")
        }
        let params = request.params
        #expect(Set(params.keys) == ["vault_id", "title", "category", "fields", "websites", "notes_b64"])
        #expect(params["vault_id"] as? String == "v1" && params["title"] as? String == "Staging admin \"eu\"")
        #expect(params["category"] as? String == "login")
        #expect(params["notes_b64"] as? String == Self.b64("Rotate after go-live."))

        let fields = try #require(params["fields"] as? [[String: Any]])
        #expect(fields.map { Set($0.keys) } == [
            ["label", "type", "purpose", "value_b64"], ["label", "type", "purpose", "value_b64"],
            ["label", "type", "section", "value_b64"],
        ])
        #expect(fields.map { $0["label"] as? String } == ["Email", "Password", "Region"])
        #expect(fields.map { $0["type"] as? String } == ["text", "concealed", "text"])
        #expect(fields.map { $0["purpose"] as? String } == ["username", "password", nil])
        #expect(fields[2]["section"] as? String == "Added by them")
        #expect(fields.map { $0["value_b64"] as? String } == [Self.b64("ada@example.com"), Self.b64("pä55\nwörd"), Self.b64("eu-1")])

        let websites = try #require(params["websites"] as? [[String: Any]])
        #expect(websites.count == 1)
        #expect(websites.first?["url_b64"] as? String == Self.b64("https://staging.example.com"))
        #expect(websites.first?["label"] as? String == "Admin")
    }

    /// Worth: catches empty optionals (no websites, empty notes or section, no purpose) being sent as empty values the helper would store or refuse.
    @Test func createItemLeavesOutWhatIsntThere() async throws {
        let (host, helper) = try await Self.make()
        host.on("item.create") { _ in .result(#"{"item_id":"it2","vault_id":"v1","title":"Wi-Fi","category":"secure_note"}"#) }
        _ = try await helper.createItem(OnePasswordNewItem(
            vaultID: "v1", title: "Wi-Fi", category: .secureNote,
            fields: [.init(label: "Password", kind: .concealed, section: "", value: Self.secret("s3cret-wifi"))],
            notes: SecretBytes([UInt8]())))
        let params = try #require(host.requests("item.create").first).params
        #expect(Set(params.keys) == ["vault_id", "title", "category", "fields"])
        #expect(params["category"] as? String == "secure_note")
        let field = try #require((params["fields"] as? [[String: Any]])?.first)
        #expect(Set(field.keys) == ["label", "type", "value_b64"])
    }

    /// Worth: catches a field value, website or note leaking into a log line or error through `description`.
    @Test func descriptionsNeverShowValues() {
        let item = OnePasswordNewItem(vaultID: "v", title: "T", category: .login,
                                      fields: [.init(label: "Password", kind: .concealed, purpose: .password, value: Self.secret("hunter2"))],
                                      websites: [.init(url: Self.secret("https://x.example"))], notes: Self.secret("note text"))
        let text = "\(item) \(item.fields) \(item.websites)"
        #expect(!text.contains("hunter2") && !text.contains("x.example") && !text.contains("note text"))
    }
}
