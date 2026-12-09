import Foundation
import Testing
import VHContract
@testable import VHTransport
@testable import VHNodes

/// The pricing source question and panel (vaulthalla-server #547): which nodes get the question, what a new S3 vault
/// sends, how an older node is recognised, and how the catalog's state reads. The daemon authorizes and records; these
/// tests stay on the client's own decisions.
@Suite struct PricingSourceTests {
    private static func decode<T: Decodable>(_ json: JSONValue) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(json))
    }

    private static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    private static func source(_ policy: String, decided: Bool? = nil, disabled: Bool = false) throws
        -> WsModel.PricingSource
    {
        try decode(["policy": .string(policy), "label": "label", "decided": .bool(decided ?? (policy != "undecided")),
                    "disabled": .bool(disabled)])
    }

    private static func status(state: String, reason: JSONValue = .null) throws -> WsModel.PricingSourceStatus {
        try decode([
            "policy": "sovereign", "label": "Full Sovereignty", "disabled": false, "state": .string(state),
            "reason": reason, "has_s3_upstream": true,
            "acquisition": ["active": false, "blocked_reason": .null, "source_url": .null, "source_origin": "hosted",
                            "last_attempt_at": .null, "last_error": .null],
            "active_catalog": .null, "providers": [], "cached_catalogs": [],
            "managed_bot": ["state": "not_installed", "reason": .null, "refusal": .null, "supported": false,
                            "needed": false, "executable": "", "version": .null, "contract": .null, "bundle": .null,
                            "commit": .null, "pid": .null, "health_status": .null, "last_publish_at": .null,
                            "last_exit": .null, "next_start_at": .null, "consecutive_crashes": 0, "providers": [],
                            "upgrade_refused": .null, "publish_error": .null],
        ])
    }

    private static func undecided() throws -> PricingSourceLookup {
        .known(PricingSourceFacts(try source("undecided")))
    }

    // MARK: Policy

    /// Worth: a node's policy maps onto the right answer, and a value a newer daemon adds is never taken for either
    /// answer (it would preselect, and show as chosen, something the operator never chose).
    @Test func policiesMapOntoTheTwoAnswersAndNothingElse() throws {
        #expect(PricingSourceFacts(try Self.source("sovereign")).policy.choice == .sovereign)
        #expect(PricingSourceFacts(try Self.source("sovereign_with_cloud_fallback")).policy.choice == .cloudFallback)
        #expect(PricingSourceFacts(try Self.source("undecided")).policy == .undecided)
        let newer = PricingSourceFacts(try Self.source("relay_only", decided: true))
        #expect(newer.policy == .other("relay_only"))
        #expect(newer.policy.choice == nil)
        // Changing it later starts from the current answer; an undecided node starts from Full Sovereignty.
        #expect(PricingSourceFacts(try Self.source("sovereign_with_cloud_fallback")).preselected == .cloudFallback)
        #expect(PricingSourceFacts(try Self.source("undecided")).preselected == .sovereign)
    }

    /// Worth: the answers go out in the daemon's spelling (`cloud-fallback`, not the Swift case name), on both the
    /// vault creation and `pricing.source.set`.
    @Test func answersUseTheDaemonsSpelling() throws {
        #expect(try Self.json(Ws.Pricing.Source.Set.Payload(policy: PricingChoice.cloudFallback.setPolicy))
                == ["policy": "cloud-fallback"])
        #expect(try Self.json(Ws.Pricing.Source.Set.Payload(policy: PricingChoice.sovereign.setPolicy))
                == ["policy": "sovereign"])
    }

    // MARK: Older nodes

    /// Worth: a node whose `meta.hello` doesn't list the command is recognised without sending anything, and a legacy
    /// node's "Unknown command" (typed or in words) hides the question and the panel instead of showing an error.
    @Test func olderNodesAreUnsupportedNotFailing() throws {
        #expect(PricingSourceLookup(support: .no, value: nil, error: nil) == .unsupported)
        #expect(PricingSourceLookup(support: .unknown, value: nil,
                                    error: .unknownCommand("pricing.source.get")) == .unsupported)
        #expect(PricingSourceLookup(support: .unknown, value: nil, error: .error("Unknown command")) == .unsupported)
        #expect(!PricingSourceLookup.unsupported.isSupported)
        // Anything else is a node that has the command but didn't answer: the panel says why, the flow goes on.
        let lost = PricingSourceLookup(support: .yes, value: nil, error: .disconnected)
        #expect(lost == .unavailable(.disconnected))
        #expect(lost.isSupported)
        #expect(PricingSourceLookup(support: .yes, value: nil, error: nil) == .pending)
        #expect(PricingSourceLookup(support: .yes, value: try Self.source("sovereign"), error: nil).facts?.decided == true)
    }

    // MARK: The question

    /// Worth: the question appears exactly when the daemon would record the answer: an S3 vault, an undecided node,
    /// pricing not switched off, an account that may answer. Anyone else creates the vault without being asked.
    @Test func questionIsAskedOnlyWhenTheAnswerCounts() throws {
        let undecided = try Self.undecided()
        #expect(PricingSourceQuestion.shouldAsk(lookup: undecided, isS3: true, maySet: true))
        #expect(!PricingSourceQuestion.shouldAsk(lookup: undecided, isS3: false, maySet: true))
        #expect(!PricingSourceQuestion.shouldAsk(lookup: undecided, isS3: true, maySet: false))
        let decided = PricingSourceLookup.known(PricingSourceFacts(try Self.source("sovereign")))
        #expect(!PricingSourceQuestion.shouldAsk(lookup: decided, isS3: true, maySet: true))
        let switchedOff = PricingSourceLookup.known(PricingSourceFacts(try Self.source("undecided", disabled: true)))
        #expect(!PricingSourceQuestion.shouldAsk(lookup: switchedOff, isS3: true, maySet: true))
        for blind in [PricingSourceLookup.pending, .unsupported, .unavailable(.timeout)] {
            #expect(!PricingSourceQuestion.shouldAsk(lookup: blind, isS3: true, maySet: true))
        }
    }

    /// Worth: an S3 vault created with the question carries the answer as `pricing_source`; one created without it
    /// carries no such key at all (an older node, or one that refuses the field, must never see it).
    @Test func vaultCreationCarriesTheAnswerOnlyWhenAsked() throws {
        var asked = Ws.Storage.Vault.Add.Payload(name: "Archive", type: .s3)
        asked.pricingSource = PricingSourceQuestion.answer(asked: true, choice: .sovereign)
        guard case .object(let sent) = try Self.json(asked) else { throw TestFailure("not an object") }
        #expect(sent["pricing_source"] == "sovereign")

        asked.pricingSource = PricingSourceQuestion.answer(asked: true, choice: .cloudFallback)
        guard case .object(let fallback) = try Self.json(asked) else { throw TestFailure("not an object") }
        #expect(fallback["pricing_source"] == "cloud-fallback")

        var plain = Ws.Storage.Vault.Add.Payload(name: "Archive", type: .s3)
        plain.pricingSource = PricingSourceQuestion.answer(asked: false, choice: .cloudFallback)
        guard case .object(let without) = try Self.json(plain) else { throw TestFailure("not an object") }
        #expect(without["pricing_source"] == nil)
    }

    /// Worth: a `denied` refusal of a creation that carried an answer stops the question, so trying again creates the
    /// vault without it; other refusals, or a refusal of a request without an answer, leave the question alone.
    @Test func deniedAnswerStopsTheQuestion() {
        #expect(PricingSourceQuestion.refusedAnswer(.denied("only super admins may choose the pricing source"),
                                                    sentAnswer: true))
        #expect(!PricingSourceQuestion.refusedAnswer(.denied("no"), sentAnswer: false))
        #expect(!PricingSourceQuestion.refusedAnswer(.invalid("bucket"), sentAnswer: true))
        #expect(!PricingSourceQuestion.refusedAnswer(nil, sentAnswer: true))
    }

    // MARK: The catalog's state

    /// Worth: the catalog reads as the daemon's plain state with its reason, and a state this build doesn't know is
    /// unknown, never current.
    @Test func catalogStateReadsPlainlyAndUnknownStaysUnknown() throws {
        let current = PricingCatalogFacts(try Self.status(state: "current"))
        #expect(current.state == .current)
        #expect(current.line == "Prices are current.")

        let stale = PricingCatalogFacts(try Self.status(state: "stale", reason: "the price catalog expired at 2026-12-01"))
        #expect(stale.stateWord == "stale")
        #expect(stale.line == "Stale: the price catalog expired at 2026-12-01.")

        let unavailable = PricingCatalogFacts(try Self.status(state: "unavailable", reason: ""))
        #expect(unavailable.state == .unavailable(reason: nil))
        #expect(unavailable.line == "Unavailable: no reason given.")

        let newer = PricingCatalogFacts(try Self.status(state: "pending_review"))
        #expect(newer.state == .unknown)
        #expect(newer.stateWord == "unknown")
        #expect(!newer.line.contains("current"))
    }
}
