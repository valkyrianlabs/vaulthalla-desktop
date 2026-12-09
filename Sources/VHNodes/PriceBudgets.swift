import Foundation
public import VHContract

// Price budget policies (Cost ▸ Budgets, and the monthly caps on an S3 gateway key): what Desktop sends to save one
// and how it words a policy's price catalog rules. Every policy requires a verified price catalog, with no opt-out
// (vaulthalla-server #565). Servers before that change still carry `require_verified_catalog` on every policy they
// return and take its absence from an upsert as true, the strict rule; later servers have no such field. Desktop never
// sends it, and a policy decodes the same with or without it.

public enum PriceBudgets {
    /// The catalog age a new policy allows (12 hours), the daemon's default.
    public static let defaultCatalogAgeSeconds: Int64 = 43_200

    /// `pricing.budget.policy.upsert` for one system or vault target: a limit left empty is no limit for that window
    /// (sent as null), the currency goes uppercase, and no catalog age means none (null).
    public static func upsert(scope: Ws.Pricing.Budget.Policy.Upsert.Payload.Scope, providerKey: String?,
                              vaultID: Int64?, mode: Ws.Pricing.Budget.Policy.Upsert.Payload.Mode, currency: String,
                              run: String, daily: String, monthly: String, allowStaleCatalog: Bool,
                              maxCatalogAgeSeconds: Int64?) -> Ws.Pricing.Budget.Policy.Upsert.Payload {
        Ws.Pricing.Budget.Policy.Upsert.Payload(
            scope: scope, providerKey: providerKey.map { .value($0) }, vaultID: vaultID.map { .value($0) },
            mode: .value(mode), currency: .value(currency.uppercased()), maxRunCost: amount(run),
            maxDailyCost: amount(daily), maxMonthlyCost: amount(monthly), allowStaleCatalog: allowStaleCatalog,
            maxCatalogAgeSeconds: maxCatalogAgeSeconds.map { .value($0) } ?? .null)
    }

    /// `s3.gateway.budget.policy.upsert`: a monthly cap in USD on a gateway key as a whole (no vault) or on one vault
    /// through it, a fresh catalog required. `mode` is the daemon's mode name; an unknown one is left out.
    public static func gatewayCap(scope: Ws.S3.Gateway.Budget.Policy.Upsert.Payload.Scope, credentialID: Int64,
                                  vaultID: Int64?, mode: String,
                                  monthly: String) -> Ws.S3.Gateway.Budget.Policy.Upsert.Payload {
        Ws.S3.Gateway.Budget.Policy.Upsert.Payload(
            scope: scope, gatewayCredentialID: credentialID, vaultID: vaultID.map { .value($0) } ?? .null,
            mode: Ws.S3.Gateway.Budget.Policy.Upsert.Payload.Mode(rawValue: mode).map { .value($0) },
            currency: .value("USD"), maxRunCost: .null, maxDailyCost: .null,
            maxMonthlyCost: .value(monthly.trimmingCharacters(in: .whitespaces)), allowStaleCatalog: false,
            maxCatalogAgeSeconds: .value(defaultCatalogAgeSeconds))
    }

    /// The price catalog rules of a policy, for its row: whether a stale catalog may still price a sync, and how old.
    /// (A verified catalog is required by every policy, so it isn't a rule of this one.)
    public static func catalogRule(_ policy: WsModel.PriceBudgetPolicy) -> String {
        guard policy.allowStaleCatalog else { return "Fresh only" }
        guard let seconds = policy.maxCatalogAgeSeconds else { return "Stale allowed" }
        return "Stale up to \(hours(seconds)) h"
    }

    /// Seconds as hours, whole where they are ("12"), else to two places ("1.50").
    public static func hours(_ seconds: Int64) -> String {
        seconds % 3600 == 0 ? String(seconds / 3600) : String(format: "%.2f", Double(seconds) / 3600)
    }

    private static func amount(_ text: String) -> Nullable<String> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? .null : .value(trimmed)
    }
}
