import Foundation
import Testing
import VHCore
@testable import VHOnePassword

/// `kit.save`, `kits.list` and `kit.reveal` against the in-memory helper (FakeHelper.swift): the request lines the client
/// writes and what it decodes. How the helper lays the kit out, verifies it and keeps it apart from key backups is the
/// helper's `go test` (internal/backup/kits_test.go).
@Suite struct RecoveryKitWireTests {
    static let document = #"{"recovery_seed":"abcdefghjkmnpqrstvwxyz01234","type":"vh.recovery-kit","v":1,"vaults":[]}"#

    /// Worth: catches the kit's document travelling as plain text (it holds the seed), a param named differently from
    /// the helper's strict decoder, or the outcome decoded wrong.
    @Test func saveSendsTheKitAsBase64AndDecodesTheOutcome() async throws {
        let host = FakeHelperHost()
        let helper = host.client()
        try await helper.checkAccount("Cooper")
        host.on("kit.save") { _ in
            .result(#"{"item_id":"k1","vault_id":"v1","created":true,"written":true,"saved_at":"2026-12-15T10:00:00Z"}"#)
        }
        let saved = try await helper.saveRecoveryKit(onePasswordVaultID: "v1", vaultUid: "0123456789abcdefghjkmnpqrs",
                                                     vaultName: "Ledger", kit: SecretBytes(Array(Self.document.utf8)))
        #expect(saved == OnePasswordKitSaved(itemID: "k1", onePasswordVaultID: "v1", written: true, savedAt: "2026-12-15T10:00:00Z"))
        let request = try #require(host.requests("kit.save").first)
        #expect(!request.text.contains("abcdefghjkmnpqrstvwxyz01234"), "the seed travels only as base64")
        #expect(Set(request.params.keys) == ["vault_id", "vault_uid", "vault_name", "kit_b64"])
        #expect(request.params["kit_b64"] as? String == Data(Self.document.utf8).base64EncodedString())
    }

    /// Worth: catches a kit's document reaching the JSON decoder (it must be lifted out like a key), or a list that
    /// drops kits.
    @Test func listAndRevealDecode() async throws {
        let host = FakeHelperHost()
        let helper = host.client()
        try await helper.checkAccount("Cooper")
        host.on("kits.list") { _ in
            .result(#"{"kits":[{"item_id":"k1","vault_id":"v1","title":"Vaulthalla recovery kit · Ledger","vault_uid":"0123456789abcdefghjkmnpqrs","vault_name":"Ledger","saved_at":"2026-12-15T10:00:00Z"}]}"#)
        }
        let kits = try await helper.listRecoveryKits(onePasswordVaultID: "v1")
        #expect(kits.map(\.id) == ["k1"] && kits.first?.vaultUid == "0123456789abcdefghjkmnpqrs" && kits.first?.vaultName == "Ledger")
        let b64 = Data(Self.document.utf8).base64EncodedString()
        host.on("kit.reveal") { _ in
            .result(#"{"item_id":"k1","vault_id":"v1","vault_uid":"0123456789abcdefghjkmnpqrs","vault_name":"Ledger","key_b64":"\#(b64)"}"#)
        }
        let document = try await helper.revealRecoveryKit(onePasswordVaultID: "v1", itemID: "k1")
        #expect(document.withUnsafeBytes { Data($0) } == Data(Self.document.utf8))
        #expect(Set(try #require(host.requests("kit.reveal").first).params.keys) == ["vault_id", "item_id"])
    }
}
