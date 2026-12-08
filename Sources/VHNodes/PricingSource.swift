import Foundation
public import VHContract
public import VHTransport

// The pricing source policy (vaulthalla-server #547): where a node may get storage prices from. Desktop asks the
// question when it gives a node an S3 upstream while the node has no answer yet (`storage.vault.add` carries it as
// `pricing_source`), and shows and changes the answer in Cost ▸ Price Catalog (`pricing.source.get`,
// `pricing.source.set`, `pricing.status`). The daemon authorizes every change (super admins only); a node older than
// these commands simply never gets the question or the panel. The words follow the web console's
// features/pricing/source.ts.

/// One of the two answers. Full Sovereignty is preselected wherever the question is asked.
public enum PricingChoice: String, CaseIterable, Identifiable, Hashable, Sendable {
    /// Full Sovereignty: only price sources inside the operator's trusted network.
    case sovereign
    /// Sovereignty with Cloud Fallback: Vaulthalla Cloud's signed price catalog is an additional source.
    case cloudFallback = "cloud-fallback"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .sovereign: PricingSourceCopy.sovereign
        case .cloudFallback: PricingSourceCopy.fallback
        }
    }

    public var hint: String {
        switch self {
        case .sovereign: PricingSourceCopy.sovereignHint
        case .cloudFallback: PricingSourceCopy.fallbackHint
        }
    }

    /// The `pricing.source.set` policy.
    public var setPolicy: Ws.Pricing.Source.Set.Payload.Policy {
        switch self {
        case .sovereign: .sovereign
        case .cloudFallback: .cloudFallback
        }
    }

    /// The `storage.vault.add` answer.
    public var vaultAnswer: Ws.Storage.Vault.Add.Payload.PricingSource {
        switch self {
        case .sovereign: .sovereign
        case .cloudFallback: .cloudFallback
        }
    }
}

/// The web console's words for the question and the panel (features/pricing/source.ts), kept identical.
public enum PricingSourceCopy {
    public static let legend = "Where may this server get storage prices from?"
    public static let sovereign = "Full Sovereignty"
    public static let sovereignHint = "A designated server in your trusted network gets prices from the providers’ "
        + "pages and shares them. No prices come from Vaulthalla Cloud, directly or through another server."
    public static let fallback = "Sovereignty with Cloud Fallback"
    public static let fallbackHint = "As Full Sovereignty, and Vaulthalla Cloud’s signed price catalog is an "
        + "additional source."
    public static let noBudgets = "Choosing a source turns on no budget and no enforcement. Estimates are public list "
        + "prices, not your invoice."
    public static let undecided = "Not chosen yet: no prices are fetched and estimates say so."
    public static let disabled = "Pricing is administratively disabled (pricing.enabled: false) in config.yaml."
    /// The catalog's state when the node didn't say, or said something this build doesn't know.
    public static let unknownState = "Unknown"
}

/// The policy a node reports (`PricingSource.policy`, `PricingSourceStatus.policy`).
public enum PricingPolicy: Hashable, Sendable {
    case undecided
    case sovereign
    case sovereignWithCloudFallback
    /// A value a newer daemon may send: shown by the daemon's label, never mapped onto a choice.
    case other(String)

    public init(_ raw: String) {
        switch raw {
        case WsModel.PricingSource.Policy.undecided: self = .undecided
        case WsModel.PricingSource.Policy.sovereign: self = .sovereign
        case WsModel.PricingSource.Policy.sovereignWithCloudFallback: self = .sovereignWithCloudFallback
        default: self = .other(raw)
        }
    }

    /// The answer this policy is, if it is one of the two.
    public var choice: PricingChoice? {
        switch self {
        case .sovereign: .sovereign
        case .sovereignWithCloudFallback: .cloudFallback
        case .undecided, .other: nil
        }
    }
}

/// What `pricing.source.get` says about one node.
public struct PricingSourceFacts: Hashable, Sendable {
    public var policy: PricingPolicy
    /// The daemon's own words for the policy ("Full Sovereignty", "Not chosen").
    public var label: String
    public var decided: Bool
    /// The administrative switch (`pricing.enabled: false`): Desktop only shows it.
    public var disabled: Bool

    public init(_ source: WsModel.PricingSource) {
        policy = PricingPolicy(source.policy)
        label = source.label
        decided = source.decided
        disabled = source.disabled
    }

    /// The answer to preselect when changing it: the current one, else Full Sovereignty.
    public var preselected: PricingChoice { policy.choice ?? .sovereign }
}

/// Whether a node has the pricing source commands and, if so, what it said.
public enum PricingSourceLookup: Hashable, Sendable {
    /// Not asked yet, or no answer yet.
    case pending
    /// The node's Vaulthalla predates the commands (`meta.hello` doesn't list them, or a legacy node refused the
    /// command as unknown): no question and no panel.
    case unsupported
    case known(PricingSourceFacts)
    /// The node has the commands but didn't answer (not connected, refused): no question; the panel says why.
    case unavailable(WsError)

    /// From the session's negotiated support for `pricing.source.get` and that query's value or error.
    public init(support: ProtocolSupport, value: WsModel.PricingSource?, error: WsError?) {
        if support == .no {
            self = .unsupported
        } else if let value {
            self = .known(PricingSourceFacts(value))
        } else if let error {
            self = error.isUnknownCommand ? .unsupported : .unavailable(error)
        } else {
            self = .pending
        }
    }

    public var facts: PricingSourceFacts? {
        if case .known(let facts) = self { return facts }
        return nil
    }

    /// Whether the node has the commands as far as anyone knows: the panel shows unless it is ``unsupported``.
    public var isSupported: Bool { self != .unsupported }
}

/// When a flow that gives a node an S3 upstream asks the question, and what it sends.
public enum PricingSourceQuestion {
    /// Ask only for an S3 upstream, on a node that reported the policy as not decided, with pricing not switched off
    /// administratively, and of an account that may answer (`maySet`: a super admin; the daemon refuses anyone else).
    /// Everything else proceeds without the question.
    public static func shouldAsk(lookup: PricingSourceLookup, isS3: Bool, maySet: Bool) -> Bool {
        guard isS3, maySet, let facts = lookup.facts else { return false }
        return !facts.decided && !facts.disabled
    }

    /// The `pricing_source` member: the answer when the question was asked, nothing otherwise.
    public static func answer(asked: Bool, choice: PricingChoice)
        -> Nullable<Ws.Storage.Vault.Add.Payload.PricingSource>?
    {
        asked ? .value(choice.vaultAnswer) : nil
    }

    /// Whether a refusal of the request that carried an answer means this account may not answer: the daemon checks
    /// the answer before it creates anything and refuses with `denied`. The flow then stops asking, so the next try
    /// goes without the answer.
    public static func refusedAnswer(_ error: WsError?, sentAnswer: Bool) -> Bool {
        guard sentAnswer, case .denied? = error else { return false }
        return true
    }
}

/// The price catalog's state as `pricing.status` reports it, in plain words. Anything the node didn't say, or said
/// in a way this build doesn't know, reads as unknown: never as current and never as a zero.
public struct PricingCatalogFacts: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case current
        case stale(reason: String?)
        case unavailable(reason: String?)
        case unknown
    }

    public struct Provider: Hashable, Sendable {
        public var provider: String
        public var confirmedAt: String?
        public var lastCheckFailed: Bool
        public var failingSince: String?
    }

    public struct Catalog: Hashable, Sendable {
        public var publisherID: String
        /// `hosted` or `independent` (a newer daemon may send others).
        public var origin: String
        public var generatedAt: String?
        public var expiresAt: String?
    }

    public var state: State
    public var policy: PricingPolicy
    public var label: String
    public var disabled: Bool
    public var activeCatalog: Catalog?
    public var providers: [Provider]

    public init(_ status: WsModel.PricingSourceStatus) {
        let reason = status.reason.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        switch status.state {
        case WsModel.PricingSourceStatus.State.current: state = .current
        case WsModel.PricingSourceStatus.State.stale: state = .stale(reason: reason)
        case WsModel.PricingSourceStatus.State.unavailable: state = .unavailable(reason: reason)
        default: state = .unknown
        }
        policy = PricingPolicy(status.policy)
        label = status.label
        disabled = status.disabled
        activeCatalog = status.activeCatalog.map {
            Catalog(publisherID: $0.publisherID, origin: $0.origin, generatedAt: $0.generatedAt, expiresAt: $0.expiresAt)
        }
        providers = status.providers.map {
            Provider(provider: $0.provider, confirmedAt: $0.confirmedAt, lastCheckFailed: $0.lastCheckFailed,
                     failingSince: $0.failingSince)
        }
    }

    /// The badge word: current, stale, unavailable or unknown.
    public var stateWord: String {
        switch state {
        case .current: "current"
        case .stale: "stale"
        case .unavailable: "unavailable"
        case .unknown: "unknown"
        }
    }

    /// The plain line the state reads as (the web's `statusLine`).
    public var line: String {
        switch state {
        case .current: "Prices are current."
        case .stale(let reason): Self.sentence("Stale", reason)
        case .unavailable(let reason): Self.sentence("Unavailable", reason)
        case .unknown: "The node reports a catalog state this version of Vaulthalla doesn't know."
        }
    }

    private static func sentence(_ word: String, _ reason: String?) -> String {
        let reason = reason ?? "no reason given"
        return "\(word): \(reason)\(reason.hasSuffix(".") ? "" : ".")"
    }
}
