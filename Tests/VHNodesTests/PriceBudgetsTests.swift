import Foundation
import Testing
import VHContract
@testable import VHNodes

/// Price budget policies without `require_verified_catalog` (vaulthalla-server #565): every policy requires a verified
/// catalog. Released servers (1.37.0 and earlier) still send the field on every policy and read its absence from an
/// upsert as true; later servers neither send nor read it. Desktop must decode both and send it to neither.
@Suite struct PriceBudgetsTests {
    private static func decode<T: Decodable>(_ type: T.Type, _ json: JSONValue) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(json))
    }

    private static func object<T: Encodable>(_ value: T) throws -> [String: JSONValue] {
        guard case .object(let members) = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
        else { throw CocoaError(.coderInvalidValue) }
        return members
    }

    /// A policy as a server returns it; `legacy` adds the field as released servers send it.
    private static func policy(legacy: Bool?, scope: String = "vault", allowStale: Bool = false,
                               maxAge: JSONValue = 43_200) -> JSONValue {
        var members: [String: JSONValue] = [
            "id": 4, "scope": .string(scope), "provider_key": .null, "vault_id": 3, "gateway_credential_id": .null,
            "mode": "enforce", "currency": "USD", "max_run_cost": .null, "max_daily_cost": .null,
            "max_monthly_cost": "25.00000000", "allow_stale_catalog": .bool(allowStale),
            "max_catalog_age_seconds": maxAge, "is_active": true,
        ]
        if let legacy { members["require_verified_catalog"] = .bool(legacy) }
        return .object(members)
    }

    // MARK: Decoding

    /// Worth: released Desktop broke when a server stopped sending the field; this one must not, and must keep reading
    /// policies from servers that still send it (true, or false from a policy saved before the option went away).
    @Test func aPolicyDecodesTheSameWithAndWithoutTheField() throws {
        let newer = try Self.decode(WsModel.PriceBudgetPolicy.self, Self.policy(legacy: nil))
        let strict = try Self.decode(WsModel.PriceBudgetPolicy.self, Self.policy(legacy: true))
        let optedOut = try Self.decode(WsModel.PriceBudgetPolicy.self, Self.policy(legacy: false))
        #expect(newer == strict)
        #expect(newer == optedOut)
        #expect(newer.maxMonthlyCost == "25.00000000")
        #expect(newer.allowStaleCatalog == false)
        #expect(newer.maxCatalogAgeSeconds == 43_200)
    }

    /// Worth: the commands that answer with a policy decode from both kinds of server too (pricing and S3 gateway).
    @Test func upsertResponsesDecodeFromOldAndNewServers() throws {
        for legacy in [nil, true, false] as [Bool?] {
            let pricing = try Self.decode(Ws.Pricing.Budget.Policy.Upsert.Response.self,
                                          ["policy": Self.policy(legacy: legacy)])
            #expect(pricing.policy.id == 4)
            let gateway = try Self.decode(Ws.S3.Gateway.Budget.Policy.Upsert.Response.self,
                                          ["policy": Self.policy(legacy: legacy, scope: "gateway_credential")])
            #expect(gateway.policy.scope == "gateway_credential")
        }
    }

    // MARK: Payloads

    /// Worth: an old server takes the field's absence as the strict default, a new one doesn't know it; either way
    /// Desktop must never send it. Also pins what a saved budget does send.
    @Test func aBudgetUpsertNeverCarriesTheField() throws {
        let payload = PriceBudgets.upsert(scope: .vault, providerKey: nil, vaultID: 3, mode: .enforce, currency: "usd",
                                          run: " ", daily: "5", monthly: " 25.50 ", allowStaleCatalog: true,
                                          maxCatalogAgeSeconds: 7200)
        let sent = try Self.object(payload)
        #expect(sent["require_verified_catalog"] == nil)
        #expect(sent["scope"] == "vault")
        #expect(sent["vault_id"] == 3)
        #expect(sent["provider_key"] == nil)
        #expect(sent["mode"] == "enforce")
        #expect(sent["currency"] == "USD")
        #expect(sent["max_run_cost"] == .null)
        #expect(sent["max_daily_cost"] == "5")
        #expect(sent["max_monthly_cost"] == "25.50")
        #expect(sent["allow_stale_catalog"] == true)
        #expect(sent["max_catalog_age_seconds"] == 7200)

        let provider = try Self.object(PriceBudgets.upsert(
            scope: .provider, providerKey: "aws-s3", vaultID: nil, mode: .report, currency: "USD", run: "", daily: "",
            monthly: "", allowStaleCatalog: false, maxCatalogAgeSeconds: nil))
        #expect(provider["require_verified_catalog"] == nil)
        #expect(provider["provider_key"] == "aws-s3")
        #expect(provider["max_catalog_age_seconds"] == .null)
    }

    /// Worth: the S3 gateway key's caps go through the other command and must leave the field out too.
    @Test func aGatewayCapNeverCarriesTheField() throws {
        let key = try Self.object(PriceBudgets.gatewayCap(scope: .gatewayCredential, credentialID: 9, vaultID: nil,
                                                          mode: "warn", monthly: " 12.50 "))
        #expect(key["require_verified_catalog"] == nil)
        #expect(key["gateway_credential_id"] == 9)
        #expect(key["vault_id"] == .null)
        #expect(key["mode"] == "warn")
        #expect(key["currency"] == "USD")
        #expect(key["max_monthly_cost"] == "12.50")
        #expect(key["allow_stale_catalog"] == false)
        #expect(key["max_catalog_age_seconds"] == 43_200)

        let vault = try Self.object(PriceBudgets.gatewayCap(scope: .gatewayCredentialVault, credentialID: 9,
                                                            vaultID: 3, mode: "unknown", monthly: "4"))
        #expect(vault["require_verified_catalog"] == nil)
        #expect(vault["vault_id"] == 3)
        #expect(vault["mode"] == nil)
    }

    // MARK: Wording

    /// Worth: the Price catalog column no longer names a rule every policy has; it says what the policy chose.
    @Test func theCatalogRuleSaysOnlyWhatThePolicyChose() throws {
        let fresh = try Self.decode(WsModel.PriceBudgetPolicy.self, Self.policy(legacy: false))
        #expect(PriceBudgets.catalogRule(fresh) == "Fresh only")
        let stale = try Self.decode(WsModel.PriceBudgetPolicy.self, Self.policy(legacy: nil, allowStale: true))
        #expect(PriceBudgets.catalogRule(stale) == "Stale up to 12 h")
        let anyAge = try Self.decode(WsModel.PriceBudgetPolicy.self,
                                     Self.policy(legacy: nil, allowStale: true, maxAge: .null))
        #expect(PriceBudgets.catalogRule(anyAge) == "Stale allowed")
        #expect(PriceBudgets.hours(5400) == "1.50")
    }
}
