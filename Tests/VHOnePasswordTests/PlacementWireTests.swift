import Foundation
import Testing
import VHCore
@testable import VHOnePassword

/// The client side of one item per vault (desktop#175) against the in-memory helper (FakeHelper.swift): the
/// `canonical` placement an upsert names, the placement a reveal is for, `item.reconcile`, and an item's placements
/// as listed and as each node sees them.
///
/// Worth: catches a renamed or missing field the helper (strict params) would refuse, a placement decoded onto the
/// wrong node, and a mirror's view that takes the core's checks or attestations instead of its own.
@Suite struct PlacementWireTests {
    private static let listing = #"""
    {"items":[{"item_id":"i1","vault_id":"opv1","title":"Vaulthalla · Photos · Home Lab","node_id":"srv-core",
    "node_name":"Home Lab","vault_uuid":"42","vault_name":"Photos","current_version":3,"key_check":"c42-3",
    "versions":[{"version":3,"key_check":"c42-3","state":"current"},{"version":2,"key_check":"c42-2","state":"needed"}],
    "issues":[],"placements":[{"node_id":"srv-a","node_name":"Offsite","vault_uuid":"7","current_version":2,
    "key_check":"c7-2","needed":[2],"versions":[{"version":2,"key_check":"c7-2","state":"current",
    "attestation":{"key_id":12,"signature":"sig"}}],"backed_up_at":"2026-12-14T10:00:00Z","issues":["v9"]}]},
    {"item_id":"i0","vault_id":"opv1","title":"old","node_id":"srv-b","vault_uuid":"9","current_version":1,
    "key_check":"c","versions":[]}]}
    """#.replacingOccurrences(of: "\n", with: "")

    @Test func placementsDecodeAndEachNodeSeesItsOwnRecord() async throws {
        let host = FakeHelperHost()
        host.on("items.list") { _ in .result(Self.listing) }
        let helper = host.client()
        try await helper.checkAccount("Cooper")
        let items = try await helper.listItems(onePasswordVaultID: "opv1")
        let item = try #require(items.first)
        #expect(items.last?.placements == [], "an item from before placements lists none")

        let placement = try #require(item.placements.first)
        #expect(placement.nodeID == "srv-a" && placement.vaultUUID == "7" && placement.currentVersion == 2)
        #expect(placement.needed == [2] && placement.issues == ["v9"] && placement.backedUpAt != nil)
        #expect(item.records(nodeID: "srv-a", vaultUUID: "7") && item.records(nodeID: "srv-core", vaultUUID: "42"))
        #expect(!item.records(nodeID: "srv-a", vaultUUID: "42") && !item.records(nodeID: "srv-b", vaultUUID: "7"))

        #expect(item.view(nodeID: "srv-core", vaultUUID: "42") == item)
        #expect(item.view(nodeID: "srv-b", vaultUUID: "9") == nil)
        let mirror = try #require(item.view(nodeID: "srv-a", vaultUUID: "7"))
        #expect(mirror.itemID == "i1" && mirror.nodeID == "srv-a" && mirror.vaultUUID == "7")
        #expect(mirror.currentVersion == 2 && mirror.keyCheck == "c7-2")
        // The version's state is the node's own (current there), not the core's (needed by it).
        #expect(mirror.versions == [StoredKeyVersion(version: 2, keyCheck: "c7-2", state: .current,
                                                     attestation: KeyAttestation(keyID: 12, signature: "sig"))])
        #expect(mirror.issues == ["v9"], "the record's issues make the node's view a mismatch")
    }

    @Test func upsertNamesTheCanonicalPlacementOnlyWhenGiven() async throws {
        let host = FakeHelperHost()
        host.on("item.upsert") { _ in
            .result(#"{"item_id":"i1","vault_id":"opv1","created":false,"written":true,"current_version":2,"key_check":"c7-2","stored_versions":[],"in_canonical":true}"#)
        }
        let helper = host.client()
        try await helper.checkAccount("Cooper")
        let canonical = PlacementRef(nodeID: "srv-core", nodeName: "Home Lab", vaultUUID: "42", vaultName: "Photos")
        for ref in [canonical, nil] {
            let outcome = try await helper.upsert(BackupUpsert(
                onePasswordVaultID: "opv1", nodeID: "srv-a", nodeName: "Offsite", vaultUUID: "7", vaultName: "Photos",
                currentVersion: 2, versions: [KeyVersion(version: 2, key: SecretBytes([UInt8](repeating: 2, count: 32)),
                                                         keyCheck: "c7-2", needed: true)],
                canonical: ref))
            #expect(outcome.inCanonicalItem, "where the helper recorded it is decoded")
        }
        let sent = host.requests("item.upsert").map(\.params)
        let named = try #require(sent.first?["canonical"] as? [String: Any])
        #expect(Set(named.keys) == ["node_id", "node_name", "vault_uuid", "vault_name"])
        #expect(named["node_id"] as? String == "srv-core" && named["vault_uuid"] as? String == "42")
        #expect(sent.last?["canonical"] == nil)
    }

    @Test func revealForAPlacementAndReconcileSendTheirParams() async throws {
        let host = FakeHelperHost()
        let key = [UInt8](repeating: 2, count: 32)
        host.on("item.reveal") { _ in
            .result(#"{"item_id":"i1","vault_id":"opv1","node_id":"srv-a","vault_uuid":"7","current_version":2,"versions":[{"version":2,"key_check":"c7-2","state":"needed","key_b64":"\#(Data(key).base64EncodedString())"}]}"#)
        }
        host.on("item.reconcile") { _ in
            .result(#"{"item_id":"i1","vault_id":"opv1","from_item_id":"i0","written":false,"covered":false,"missing":[3],"reason":"the vault's item doesn't hold every key version the older item holds","node_id":"srv-a","vault_uuid":"7","stored_versions":[]}"#)
        }
        let helper = host.client()
        try await helper.checkAccount("Cooper")
        let revealed = try await helper.reveal(
            onePasswordVaultID: "opv1", itemID: "i1", versions: [2],
            placement: PlacementRef(nodeID: "srv-a", nodeName: "Offsite", vaultUUID: "7", vaultName: "Photos"))
        #expect(revealed.nodeID == "srv-a" && revealed.vaultUUID == "7" && revealed.versions.map(\.keyCheck) == ["c7-2"])
        let outcome = try await helper.reconcile(ReconcileRequest(onePasswordVaultID: "opv1", itemID: "i1", fromItemID: "i0"))
        #expect(outcome == ReconcileOutcome(itemID: "i1", fromItemID: "i0", written: false, covered: false, missing: [3],
                                            reason: "the vault's item doesn't hold every key version the older item holds"))

        let reveal = try #require(host.requests("item.reveal").first).params
        #expect(Set(reveal.keys) == ["vault_id", "item_id", "versions", "node_id", "vault_uuid"])
        #expect(reveal["node_id"] as? String == "srv-a" && reveal["vault_uuid"] as? String == "7")
        let reconcile = try #require(host.requests("item.reconcile").first)
        #expect(Set(reconcile.params.keys) == ["vault_id", "item_id", "from_item_id"] && !reconcile.text.contains("key_b64"))
    }
}
