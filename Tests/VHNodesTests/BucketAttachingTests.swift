import Foundation
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// A local vault's first bucket: what the person is told before it starts is true and complete, nothing starts without
/// their approval of exactly this vault, and a move that stopped says why and how to go on.
@Suite(.timeLimit(.minutes(1))) struct BucketAttachingTests {
    // MARK: Samples

    private static func draft(key: Int64? = 1, bucket: String = " archive-pictures ", tier: String = "deep_archive")
        -> NewBucketDraft {
        var draft = NewBucketDraft()
        draft.apiKeyID = key
        draft.bucket = bucket
        draft.storageTier = tier
        return draft
    }

    private static func status(_ state: String, type: String = "local", key: Int64? = 1, abortAt: Int64? = nil,
                               doneAt: Int64? = nil, abortedAt: Int64? = nil, error: String? = nil,
                               detachedAt: Int64? = nil) -> WsModel.VaultRemoteStatus {
        .init(vaultID: 7, vaultName: "Pictures", type: type, remote: "attaching:\(state)",
              attach: .init(state: state, origin: "byos", apiKeyID: key, bucket: "archive-pictures",
                            storageTier: "deep_archive", startedAt: 1, attempts: 1, acceptUnpriced: false, doneAt: doneAt,
                            abortedAt: abortedAt, abortRequestedAt: abortAt, rotationQueued: false, lastError: error),
              detach: detachedAt.map {
                  .init(state: "done", mode: "hydrate", bucket: "older", startedAt: 1, attempts: 1, doneAt: $0,
                        items: .init(filesPending: 0, filesVerified: 0, filesFailed: 0, filesFetched: 0, envelopes: 0,
                                     envelopesCopied: 0))
              },
              items: .init(filesPending: 0, filesSent: 0, filesFailed: 0, envelopes: 0, metadataObjects: 0, orphans: 0))
    }

    private static func keys(rotating: Bool = false, missing: [Int64] = [], state: String? = "not_required",
                             exportCurrent: Bool = false) -> WsModel.VaultKeyStatus {
        .init(vaultID: 7, vaultName: "Pictures", deleted: false, version: 1, keyAvailable: true,
              rotationInProgress: rotating, neededVersions: [], missingVersions: missing,
              recovery: state.map {
                  .init(required: false, state: $0, recipients: 0, uncoveredVersions: [], exportCurrent: exportCurrent,
                        rotationNeeded: false)
              })
    }

    private static func source(_ policy: String, decided: Bool, disabled: Bool = false) -> PricingSourceFacts {
        PricingSourceFacts(.init(policy: policy, label: "", decided: decided, disabled: disabled))
    }

    // MARK: Which servers

    /// Worth: starting without being able to follow or stop it, or to see the bucket afterwards, would leave a person
    /// stranded, so all of the commands are needed, and a server that says nothing is never taken to have them.
    @MainActor @Test func onlyAServerThatCanAlsoFollowAndStopItIsOffered() {
        func offers(_ commands: Set<String>) -> Bool {
            let queries = NodeQueries(transport: ScriptedNode())
            queries.protocolChanged(NodeProtocol(
                state: .negotiated, version: 1, serverName: "vaulthalla", serverVersion: "1.42.0", serverRange: 1...1,
                capabilities: [], commands: commands,
                contract: .init(contractVersion: 3, contractHash: "", wsHash: "", modelsHash: "")))
            return queries.attachesBuckets
        }
        let all: Set = ["vault.remote.attach", "vault.remote.status", "vault.remote.abort", "vault.remote.list"]
        #expect(offers(all))
        for command in all { #expect(!offers(all.subtracting([command]))) }
        #expect(!NodeQueries(transport: ScriptedNode()).attachesBuckets)
    }

    // MARK: What is sent

    /// Worth: the server gets exactly what the person chose: a tier left at the provider's default isn't sent as an
    /// empty one, and a pricing answer only when the question was asked.
    @Test func theRequestIsWhatWasChosen() throws {
        let archive = try #require(Self.draft().attachPayload(vaultID: 7, acceptUnpriced: true))
        #expect(archive == .init(vaultID: 7, apiKeyID: 1, bucket: "archive-pictures", storageTier: .value("deep_archive"),
                                 acceptUnpriced: true))
        let plain = try #require(Self.draft(tier: "").attachPayload(vaultID: 7, acceptUnpriced: false, pricing: .cloudFallback))
        #expect(plain.storageTier == nil && plain.acceptUnpriced == false && plain.pricingSource == .value(.cloudFallback))
        #expect(Self.draft(key: nil).attachPayload(vaultID: 7, acceptUnpriced: true) == nil)
        #expect(Self.draft(bucket: "  ").attachPayload(vaultID: 7, acceptUnpriced: true) == nil)
    }

    /// Worth: one approval for exactly this vault starts it; one for another vault is never signed.
    @Test func startingIsApprovedForThisVaultOnly() async throws {
        let answer = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Self.status("preparing")))
        let payload = try #require(Self.draft().attachPayload(vaultID: 7, acceptUnpriced: true))
        let node = VaultBucketsTests.node("vault.remote.attach", asks: "vault.remote.attach:7", answer: answer)
        guard case .done(let status) = await BucketCommands(node, vaultID: 7)
            .attach(payload, signer: SoftwareApprovalKey(), context: VaultBucketsTests.context)
        else { throw TestFailure("not started") }
        #expect(BucketOperation(status)?.kind == .attach)

        let other = VaultBucketsTests.node("vault.remote.attach", asks: "vault.remote.attach:70", answer: answer)
        guard case .failed = await BucketCommands(other, vaultID: 7)
            .attach(payload, signer: SoftwareApprovalKey(), context: VaultBucketsTests.context)
        else { throw TestFailure("another vault's target was accepted") }
        #expect(other.count(of: "device.approval.challenge") == 0)
    }

    // MARK: What is said first

    /// Worth: archive storage costs hours and money to read again, so its wait and shortest billing time are said
    /// before anything starts; a tier read at once never claims a wait, and only what applies is said.
    @Test func archiveTiersSayTheirWaitAndMinimumFirst() throws {
        let deep = AttachReview(tier: "deep_archive", provider: "AWS").warnings
        guard case .archive? = deep.first, deep.count == 1 else { throw TestFailure("\(deep)") }
        let words = deep[0].paragraphs.joined(separator: " ")
        #expect(words.contains("12 to 48 hours") && words.contains("180 days") && words.contains("AWS bills"))
        #expect(AttachReview(tier: "glacier", provider: "AWS").warnings[0].paragraphs.joined().contains("90 days"))

        let infrequent = AttachReview(tier: "standard_ia", provider: "AWS").warnings
        #expect(infrequent.count == 1 && infrequent[0].paragraphs.joined().contains("30 days"))
        #expect(!infrequent[0].paragraphs.joined().contains("restore"))
        #expect(AttachReview(tier: "", provider: "AWS").warnings.isEmpty)
        #expect(AttachReview(tier: "", provider: "Backblaze B2").warnings == [.backblazeLifecycle])
        #expect(AttachReview(tier: "", provider: nil).warnings.isEmpty)
    }

    /// Worth: a person isn't sent through an approval for a start the server is sure to stop for want of a price, and
    /// a server that may well know the price isn't said to lack it.
    @Test func anUnknownCostIsAcceptedBeforeTheStart() {
        func cost(_ tier: String, _ source: PricingSourceFacts?) -> AttachCost {
            AttachCost(tier: tier, provider: "AWS", source: source, catalog: nil)
        }
        let decided = Self.source("sovereign", decided: true)
        #expect(cost("standard", decided) == .workedOut && cost("", nil) == .workedOut)
        #expect(cost("deep_archive", decided) == .doubtful(tier: "Glacier Deep Archive"))
        #expect(!cost("deep_archive", decided).needsAcceptance)
        #expect(cost("standard", Self.source("undecided", decided: false)).needsAcceptance)
        #expect(cost("standard", Self.source("sovereign", decided: true, disabled: true)).needsAcceptance)
        #expect(AttachCost(tier: "cold", provider: "MinIO", source: decided, catalog: nil) == .workedOut)
    }

    /// Worth: what the server would refuse for the vault's keys is said before the form is filled in, with the way
    /// out; what isn't known is left to the server.
    @Test func whatIsMissingIsSaidBeforeTheForm() {
        func refusal(_ keys: WsModel.VaultKeyStatus?) -> BucketRefusal? { .knownBeforeAttaching(keys, vaultID: 7) }
        #expect(refusal(Self.keys())?.place == .recoveryKeys)
        #expect(refusal(Self.keys(state: "recovery_material_missing"))?.place == .recoveryKeys)
        #expect(refusal(Self.keys(state: "export", exportCurrent: true)) == nil)
        #expect(refusal(Self.keys(exportCurrent: true)) == nil)
        #expect(refusal(Self.keys(state: "recipient")) == nil)
        #expect(refusal(Self.keys(state: nil)) == nil && refusal(nil) == nil)
        #expect(refusal(Self.keys(rotating: true, state: "export")) == BucketRefusal(code: "key_rotation_running", vaultID: 7))
        #expect(refusal(Self.keys(missing: [2], state: "export"))?.place == .recoveryKeys)
    }

    /// Worth: this command has no code of its own for a bucket another vault has; a person still reads that, and not
    /// for other conflicts.
    @Test func aBucketThatIsTakenSaysSo() {
        let taken = WsError.refused(code: "conflict", message: "bucket 'b' is already the storage of vault 3 (or reserved by its attach) with API key 1")
        #expect(BucketRefusal(taken, vaultID: 7) == BucketRefusal(code: "bucket_in_use", vaultID: 7))
        #expect(BucketRefusal(.refused(code: "conflict", message: "vault 'a' already has a remote attach (uploading)"),
                              vaultID: 7) == nil)
    }

    // MARK: While it runs, and after

    /// Worth: a move that stopped is taken up again with the same credential, bucket and tier, or only ended when its
    /// credential is gone; after the switch it can't be ended any more.
    @Test func aStoppedMoveIsResumedAsItWasStarted() throws {
        let stopped = try #require(BucketOperation(Self.status("failed", error: "The bucket answered 403.")))
        #expect(stopped.attachDraft == Self.draft(bucket: "archive-pictures"))
        #expect(stopped.canAbort && stopped.error == "The bucket answered 403." && stopped.unpriced == nil)
        #expect(stopped.resumable == nil)

        let orphan = try #require(BucketOperation(Self.status("failed", key: nil)))
        #expect(orphan.attachDraft == nil && orphan.canAbort && orphan.explanation.contains("deleted"))

        let running = try #require(BucketOperation(Self.status("uploading")))
        #expect(running.attachDraft == nil && running.canAbort && !running.hasSwitched)
        let switched = try #require(BucketOperation(Self.status("cutover", type: "s3")))
        #expect(!switched.canAbort && switched.hasSwitched && switched.explanation != running.explanation)
        for text in [stopped, orphan, running, switched].map(\.explanation) {
            #expect(!text.contains("web console") && !text.contains("vh "))
        }
    }

    /// Worth: ending it deletes the uploads, but an archive's shortest billing time is still charged, so that is said.
    @Test func endingItSaysWhatIsStillBilled() throws {
        var operation = try #require(BucketOperation(Self.status("uploading")))
        #expect(operation.storageTier == "deep_archive")
        #expect(AttachStopText.billing(operation)?.contains("180 days") == true)
        operation.unpriced = "no price"
        #expect(AttachStopText.billing(operation) == nil, "nothing was uploaded")
        operation.unpriced = nil
        for tier in ["standard", nil] {
            operation.storageTier = tier
            #expect(AttachStopText.billing(operation) == nil)
        }
    }

    /// Worth: a stopped move that is being ended is neither resumed nor ended twice, and is followed until it's gone.
    @Test func endingAStoppedMoveIsFollowedToTheEnd() throws {
        let ending = try #require(BucketOperation(Self.status("failed", abortAt: 5, error: "No.")))
        #expect(!ending.canAbort && ending.attachDraft == nil && ending.isWorking)
        #expect(BucketOperation(Self.status("failed"))?.isWorking == false)
    }

    /// Worth: the server names its command line's flag when it has no price; a person gets the question instead, with
    /// the server's reason.
    @Test func aMissingPriceIsAQuestionNotAFlag() throws {
        let error = "the attach's cost can't be priced (the price catalog has no price (yet) for storage tier deep_archive: its cost is unknown); start it again with --accept-unpriced to accept that"
        let stopped = try #require(BucketOperation(Self.status("failed", error: error)))
        #expect(stopped.unpriced == "the price catalog has no price (yet) for storage tier deep_archive: its cost is unknown" && stopped.error == nil)
        // Nothing was uploaded, so nothing says that something was.
        #expect(!stopped.explanation.contains("uploaded"))
    }

    /// Worth: after the switch the person is told once where the files are; a vault that has long moved, or has left
    /// its bucket since, isn't explained again, and a stopped move is never called done.
    @Test func theOutcomeIsSaidWhileItIsNews() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func outcome(_ status: WsModel.VaultRemoteStatus) -> BucketAttachOutcome? { BucketAttachOutcome(status, now: now) }
        #expect(outcome(Self.status("done", type: "s3", doneAt: 999_000)) == .moved(bucket: "archive-pictures", at: 999_000))
        #expect(outcome(Self.status("done", type: "s3", doneAt: 100_000)) == nil)
        #expect(outcome(Self.status("done", doneAt: 999_000, detachedAt: 999_500)) == nil)
        #expect(outcome(Self.status("aborted", abortedAt: 5)) == .stopped(bucket: "archive-pictures", at: 5))
        #expect(outcome(Self.status("aborted", abortedAt: 5, detachedAt: 6)) == nil)
        #expect(outcome(Self.status("uploading")) == nil && BucketAttachOutcome(nil) == nil)
    }

    /// Worth: a limit never frees a file whose other copy is archived, so an archived vault isn't told that it does,
    /// and only a Cache vault is told that files can leave at all.
    @Test func whereFilesAreFollowsTheStrategyAndTier() {
        #expect(AttachedVaultText.text(strategy: "cache", isArchive: false).contains("set a limit"))
        #expect(!AttachedVaultText.text(strategy: "cache", isArchive: true).contains("limit"))
        #expect(AttachedVaultText.text(strategy: "sync", isArchive: true).contains("Choose Cache"))
    }
}
