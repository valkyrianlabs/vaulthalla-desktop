import CryptoKit
import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// One vault in several buckets: what the app says about them is the server's own figures, an unknown stays unknown,
/// a refusal always says what to do, and nothing starts without the person's approval of exactly this vault.
@Suite(.timeLimit(.minutes(1))) struct VaultBucketsTests {
    typealias Fill = VaultBucket.Fill
    typealias Access = WsModel.VaultRemoteAccess

    // MARK: Samples

    private static func fill(files: Int64 = 1200, bytes: Int64 = 80_000_000_000, pending: Int64 = 0,
                             pendingBytes: Int64 = 0, waiting: Int64 = 0, waitingBytes: Int64 = 0,
                             unavailable: Int64 = 0, missing: Int64 = 0) -> Fill {
        Fill(files: files, bytes: bytes, pendingFiles: pending, pendingBytes: pendingBytes, waitingForRestore: waiting,
             waitingBytes: waitingBytes, sourceUnavailable: unavailable, missing: missing)
    }

    private static func bucket(_ id: Int64 = 2, name: String = "b2", bucket: String = "photos-b2",
                               state: String = "active", fill: Fill? = nil, access: Access? = nil,
                               pass: VaultBucket.LastPass? = nil, lastError: String? = nil) -> VaultBucket {
        VaultBucket(id: id, name: name, apiKeyID: 2, bucket: bucket, state: state, addedAt: 1, access: access,
                    lastPass: pass.map { .value($0) }, fill: fill.map { .value($0) },
                    lastError: lastError.map { .value($0) })
    }

    static func vault(layout: String? = "opaque_v1", remotes: [VaultBucket]? = nil,
                              sync: (strategy: String, conflict: String)? = nil) throws -> WsModel.Vault {
        guard case .object(var members) = Samples.vault(id: 7, name: "Photos") else { throw TestFailure("not an object") }
        members["type"] = "s3"
        members["bucket"] = "photos-aws"
        members["api_key_id"] = 1
        var vault: WsModel.Vault = try decode(.object(members))
        vault.storageLayout = layout
        vault.remotes = remotes
        if let sync {
            vault.sync = try decode([
                "id": 1, "vault_id": 7, "interval": "5m 0s", "enabled": true, "last_sync_at": "", "last_success_at": "",
                "created_at": "", "updated_at": "", "strategy": .string(sync.strategy),
                "conflict_policy": .string(sync.conflict),
                "s3_request_budget": ["list_requests": .null, "head_requests": .null, "get_requests": .null,
                                      "put_requests": .null, "copy_requests": .null, "delete_requests": .null,
                                      "downloaded_bytes": .null],
                "max_remote_index_age_seconds": .null,
            ])
        }
        return vault
    }

    private static func decode<T: Decodable>(_ json: JSONValue) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(json))
    }

    private static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    // MARK: Older servers

    /// Worth: a server without the bucket commands keeps today's screens: 1.40.0 has some `vault.remote.*` commands but
    /// not these, and a server that says nothing is never taken to have them.
    @MainActor @Test func onlyAServerWithTheCommandsShowsBuckets() {
        func shows(_ commands: Set<String>?) -> Bool {
            let queries = NodeQueries(transport: ScriptedNode())
            if let commands {
                queries.protocolChanged(NodeProtocol(
                    state: .negotiated, version: 1, serverName: "vaulthalla", serverVersion: "1.40.0", serverRange: 1...1,
                    capabilities: [], commands: commands,
                    contract: .init(contractVersion: 3, contractHash: "", wsHash: "", modelsHash: "")))
            } else {
                queries.protocolChanged(.legacy)
            }
            return queries.showsBuckets
        }
        let released: Set = ["vault.remote.attach", "vault.remote.detach", "vault.remote.status", "vault.remote.abort"]
        #expect(!shows(released) && !shows(nil))
        #expect(shows(released.union(["vault.remote.list"])))
        #expect(!NodeQueries(transport: ScriptedNode()).showsBuckets)
    }

    // MARK: What a bucket holds

    /// Worth: "100%" is a promise that the copy is complete, so neither rounding nor files without a size may reach
    /// it, and a vault without files is complete.
    @Test func theShareIsNeverCompleteWhileAFileIsMissing() {
        #expect(Self.fill().percentText == "100%")
        #expect(Self.fill(files: 0, bytes: 0).percentText == "100%")
        #expect(Self.fill(pending: 700, pendingBytes: 44_000_000_000, waiting: 12, waitingBytes: 4_000_000_000).percentText == "40%")
        #expect(Self.fill(pending: 1, pendingBytes: 1).percentText == "99%")
        // An empty file is missing: no bytes are, so the files decide.
        let empty = Self.fill(pending: 1)
        #expect(empty.share < 1 && empty.percentText == "99%")
        // A file whose size isn't known can't be counted in bytes.
        #expect(Self.fill(missing: 600).percentText == "50%")
        // More lacking than there are files (counted at different moments) never goes below nothing.
        #expect(Self.fill(files: 3, pending: 5, pendingBytes: 90_000_000_000).share == 0)
        #expect(Self.fill(pending: 30).filesText == "\(1170.formatted()) of \(1200.formatted())")
        #expect(Self.fill().filesText == "All \(1200.formatted())")
    }

    /// Worth: no figure is made up when the server gives none, a complete bucket in use shows no bar, and each thing
    /// the missing files wait for is named with what the person can do.
    @Test func fillingSaysWhatTheMissingFilesWaitFor() throws {
        #expect(BucketFilling(Self.bucket(state: "filling"), syncEnabled: true) == nil)
        #expect(BucketFilling(Self.bucket(fill: Self.fill()), syncEnabled: true) == nil)
        #expect(BucketFilling(Self.bucket(state: "removing", fill: Self.fill(pending: 3)), syncEnabled: true) == nil)

        let filling = try #require(BucketFilling(
            Self.bucket(state: "filling", fill: Self.fill(pending: 700, pendingBytes: 44_000_000_000, waiting: 12,
                                                          waitingBytes: 4_000_000_000, unavailable: 1, missing: 2)),
            syncEnabled: false))
        #expect(filling.headline.hasPrefix("700 files (") && filling.headline.hasSuffix(") left to send"))
        #expect(filling.notes.count == 4)
        #expect(filling.notes[0].text.contains("vh fs restore"))
        #expect(filling.notes[1].text == "1 file can't be read from another bucket right now.")
        #expect(filling.notes[2].isSerious && filling.notes[2].text.hasPrefix("2 files are neither"))
        #expect(filling.notes[3].text.contains("sync is off"))

        let paused = try #require(BucketFilling(
            Self.bucket(state: "paused", fill: Self.fill(pending: 30, pendingBytes: 2_000_000_000)), syncEnabled: false))
        #expect(paused.headline.hasSuffix("wait until you resume") && paused.notes.isEmpty)
        let checked = try #require(BucketFilling(Self.bucket(state: "filling", fill: Self.fill()), syncEnabled: nil))
        #expect(checked.headline == "Every file is there. The next sync checks them.")
    }

    // MARK: State, sync, access

    /// Worth: a state, sync result or access this version doesn't know is never shown as healthy.
    @Test func unknownIsNeverShownAsHealthy() {
        #expect(BucketState("active").label == "Active")
        #expect(BucketState("hibernating").label == "hibernating")
        #expect(BucketState("").label == "Unknown")
        #expect(BucketState("removing").isMoving && BucketState("filling").isMoving && !BucketState("paused").isMoving)

        #expect(Self.bucket().lastSync == .never)
        #expect(Self.bucket(pass: .init(status: "running", startedAt: 5)).lastSync == .running(since: 5))
        #expect(Self.bucket(pass: .init(status: "success", startedAt: 5, finishedAt: 9)).lastSync == .succeeded(at: 9))
        #expect(Self.bucket(pass: .init(status: "cancelled", startedAt: 5)).lastSync == .stopped(at: 5))
        #expect(Self.bucket(pass: .init(status: "stalled", startedAt: 5)).lastSync == .failed(at: 5))

        #expect(Access(mode: "full").label == "Full")
        #expect(Access(mode: "append_only").label == "append_only")
    }

    /// Worth: the reason a bucket is behind is shown once: from its last error, else from its failed sync, and not on
    /// a bucket the person paused.
    @Test func theSyncProblemIsTheServersReason() {
        let failed = VaultBucket.LastPass(status: "error", startedAt: 5, finishedAt: 6, error: "403 Forbidden")
        #expect(Self.bucket(pass: failed).syncProblem == "403 Forbidden")
        #expect(Self.bucket(pass: failed, lastError: "No route").syncProblem == "No route")
        #expect(Self.bucket(state: "paused", pass: failed, lastError: "No route").syncProblem == nil)
        #expect(Self.bucket(pass: .init(status: "success", startedAt: 5, error: "old")).syncProblem == nil)
    }

    /// Worth: limited access says what still works and gives the one command that ends it, naming the bucket only
    /// where the vault has several (the server refuses an ambiguous one, and needs no name for one).
    @Test func limitedAccessNamesTheCommandThatEndsIt() throws {
        let readOnly = Access(mode: "read_only", reason: "monthly budget reached", setBy: "user:ada", setAt: 9)
        let limit = try #require(BucketAccessLimit(Self.bucket(name: "aws", access: readOnly), vaultID: 4, several: true))
        #expect(limit.command == "vh vault remote access 4 --set full --remote aws")
        #expect(limit.reason == "monthly budget reached" && limit.setBy == "ada")
        let none = Access(mode: "none", setBy: "system:storage")
        let single = try #require(BucketAccessLimit(Self.bucket(access: none), vaultID: 4, several: false))
        #expect(single.command == "vh vault remote access 4 --set full" && single.setBy == "the server")
        #expect(single.text.contains("can't be opened"))
        #expect(BucketAccessLimit(Self.bucket(access: Access(mode: "full")), vaultID: 4, several: true) == nil)
        #expect(BucketAccessLimit(Self.bucket(), vaultID: 4, several: true) == nil)
    }

    /// Worth: a rank set from the command line stays selectable and is never rewritten as First or Last.
    @Test func aReadRankFromElsewhereKeepsItsPlace() {
        #expect(BucketReadOrder(nil).label == "By price")
        #expect(BucketReadOrder(0) == .first && BucketReadOrder(1000).label == "Last")
        #expect(BucketReadOrder(40).label == "Position 40")
        #expect(BucketReadOrder.choices(current: .rank(40)).last == .rank(40))
        #expect(BucketReadOrder.choices(current: .last).count == 3)
    }

    /// Worth: a vault's row names every bucket and every credential in use, and an older server's one bucket reads as
    /// it always did, without a state the server never gave.
    @Test func aVaultNamesAllItsBuckets() throws {
        let older = try Self.vault(layout: nil)
        #expect(older.bucketsText == "photos-aws" && older.bucketCredentialIDs == [1] && !older.hasSeveralBuckets)
        let several = try Self.vault(remotes: [
            VaultBucket(id: 1, name: "aws", apiKeyID: 1, bucket: "photos-aws", state: "active", addedAt: 1),
            Self.bucket(state: "filling"),
        ])
        #expect(several.bucketsText == "photos-aws, photos-b2 (filling)")
        #expect(several.bucketNames == ["photos-aws", "photos-b2"] && several.bucketCredentialIDs == [1, 2])
        #expect(several.hasSeveralBuckets)
    }

    /// Worth: saving a bucket's settings sends only what changed, clears a tier the way the server reads it, and puts
    /// the read order back to "by price" with an explicit null rather than leaving it.
    @Test func bucketSettingsSendOnlyChanges() throws {
        var saved = Self.bucket()
        saved.storageTier = "standard_ia"
        saved.readRank = 40
        var draft = BucketSettingsDraft(saved)
        #expect(draft.payload(saved: saved, vaultID: 7) == nil)
        draft.storageTier = ""
        #expect(try Self.json(try #require(draft.payload(saved: saved, vaultID: 7)))
            == ["vault_id": 7, "remote_id": 2, "storage_tier": "default"])
        draft = BucketSettingsDraft(saved)
        draft.readOrder = .byPrice
        #expect(try Self.json(try #require(draft.payload(saved: saved, vaultID: 7)))
            == ["vault_id": 7, "remote_id": 2, "read_rank": .null])
        #expect(try Self.json(saved.pausePayload(true, vaultID: 7)) == ["vault_id": 7, "remote_id": 2, "paused": true])
    }

    // MARK: Adding

    /// Worth: the form refuses what the server would, before a request: digits alone name a bucket by number in
    /// commands, and a taken name is ambiguous.
    @Test(arguments: [("b2", true), ("b2-eu_1", true), ("9b", true), ("", true), ("42", false), ("B2", false),
                      ("-b2", false), ("_b", false), ("b 2", false), ("café", false), ("aws", false),
                      (String(repeating: "a", count: 32), true), (String(repeating: "a", count: 33), false)])
    func shortNames(name: String, isValid: Bool) {
        var draft = NewBucketDraft()
        draft.name = name
        #expect((draft.nameProblem(taken: ["aws"]) == nil) == isValid)
    }

    /// Worth: asking for the estimate never carries `start`, and an empty name or tier is left to the server.
    @Test func theEstimateRequestStartsNothing() throws {
        var draft = NewBucketDraft()
        #expect(draft.estimatePayload(vaultID: 7, taken: []) == nil)
        draft.apiKeyID = 2
        draft.bucket = " photos-b2 "
        #expect(try Self.json(try #require(draft.estimatePayload(vaultID: 7, taken: [])))
            == ["vault_id": 7, "api_key_id": 2, "bucket": "photos-b2", "start": false])
        draft.name = "42"
        #expect(draft.estimatePayload(vaultID: 7, taken: []) == nil)
    }

    private static func estimate(upload: String? = "0.01", fetched: [String?] = [], currency: String? = "USD",
                                 unpriced: String? = nil, tier: String? = nil, provider: String = "AWS S3",
                                 sync: Bool = true, waiting: Int64 = 0, missing: Int64 = 0) -> BucketEstimate {
        BucketEstimate(.init(
            vaultID: 7, vaultName: "Photos", bucket: "photos-b2", provider: provider, storageTier: tier, started: false,
            syncEnabled: sync, estimate: .init(
                files: 1200, bytes: 80, diskFiles: 1000, diskBytes: 60,
                fetched: fetched.enumerated().map { index, cost in
                    .init(remoteID: Int64(index), remote: "r\(index)", bucket: "bucket-\(index)", files: 188,
                          bytes: 16_000_000_000, estimatedCost: cost)
                },
                upload: .init(files: 1188, bytes: 76, estimatedCost: upload), checkFiles: 0, checkBytes: 0,
                waitingForRestore: waiting, waitingBytes: 4, sourceUnavailable: 0, missing: missing,
                currency: currency, unpriced: unpriced)))
    }

    /// Worth: a person agrees to a price, so the total is the exact sum, or unknown the moment one part has no price;
    /// never a smaller number than what will be billed.
    @Test func theTotalIsTheWholeSumOrUnknown() {
        #expect(Self.estimate(fetched: ["1.44"]).total == Decimal(string: "1.45"))
        #expect(Self.estimate(upload: "0.00").total == 0)
        #expect(Self.estimate(fetched: ["1.44", nil]).total == nil)
        #expect(Self.estimate(upload: "about 1").total == nil)
        #expect(Self.estimate(currency: nil).total == nil)
        let unpriced = Self.estimate(unpriced: "no price for this region")
        #expect(unpriced.total == nil && unpriced.unpricedReason == "no price for this region")
    }

    /// Worth: what costs money later or keeps the copy incomplete is said before the person agrees.
    @Test func theEstimateWarnsBeforeAnythingStarts() {
        #expect(Self.estimate().warnings.isEmpty)
        #expect(Self.estimate(fetched: ["1"]).warnings == [.downloadsBilled])
        #expect(Self.estimate(provider: "Backblaze B2").warnings == [.backblazeLifecycle])
        #expect(Self.estimate(sync: false).warnings == [.syncOff])
        #expect(Self.estimate(waiting: 1, missing: 2).warnings
            == [.waitingForRestore(files: 1, bytes: 4), .nothingToCopy(files: 2)])
        #expect(Self.estimate(tier: "deep_archive").warnings.first?.text.contains("12 to 48 hours") == true)
        #expect(Self.estimate(tier: "glacier_ir").warnings.isEmpty)
        #expect(BucketEstimate.Warning.backblazeLifecycle.text.contains("prefix o/"))
    }

    /// Worth: a vault that can't have another bucket says why without a request, and a vault whose layout the server
    /// doesn't report is left to the server.
    @Test func aVaultThatCantHaveAnotherBucketSaysWhy() throws {
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(), buckets: 1) == nil)
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(layout: nil), buckets: 1) == nil)
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(layout: "transparent"), buckets: 1) == .notEncrypted)
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(layout: "path_v0"), buckets: 1)?.command
            == "vh vault migrate-layout 7")
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(), buckets: 4)?.text.contains("4 buckets") == true)
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(sync: ("mirror", "keep_remote")), buckets: 1)?.place == .sync)
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(sync: ("mirror", "keep_local")), buckets: 1) == nil)
        // Servers from 1.44 on have one rule for every vault and its bucket.
        #expect(BucketRefusal.knownBeforeAdding(try Self.vault(sync: ("mirror", "ask")), buckets: 1, oneRule: true) == nil)
        #expect(!MirrorPolicyRule.isRefused(strategy: "sync", conflict: "keep_newest"))
    }

    // MARK: Refusals

    /// Worth: a refusal the contract knows never reaches a person as a bare code: every one of these commands' codes
    /// has words, or is on the short list whose sentence is the server's.
    @Test func everyRefusalTheContractKnowsHasWords() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "contract/wsContract.json")
        let contract = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let commands = try #require(contract["ws"] as? [[String: Any]])
        for name in ["vault.remote.attach", "vault.remote.add", "vault.remote.set", "vault.remote.remove",
                     "vault.remote.abort"] {
            let command = try #require(commands.first { $0["command"] as? String == name })
            let codes = try #require(command["refusal_kinds"] as? [String])
            #expect(!codes.isEmpty)
            for code in codes where !BucketRefusal.generalCodes.contains(code) {
                let words = BucketRefusal(code: code, vaultID: 7)
                #expect(words != nil, "\(name) can refuse with \(code), which has no words")
                // The person's word is bucket; "remote" is the command line's.
                let text = words?.text.replacing("vh vault remote", with: "") ?? ""
                #expect(!text.contains(code) && !text.contains("remote"), "\(code): \(text)")
            }
        }
        #expect(BucketRefusal(.denied("No."), vaultID: 7) == nil)
        #expect(BucketRefusal(.refused(code: "something_new", message: "New."), vaultID: 7) == nil)
        #expect(BucketRefusal(.refused(code: "bucket_not_empty", message: ""), vaultID: 7) != nil)
    }

    // MARK: Removing

    private static func removal(blockers: [String] = [], held: Int64 = 1170, diskOnly: Int64 = 0, onlyCopy: Int64 = 0,
                                unreadable: Int64 = 0, archived: Int64 = 0, trash: Int64 = 0, versions: Int64 = 0,
                                fetchCost: String? = nil, currency: String? = "USD") -> WsModel.VaultRemoteRemoval {
        .init(vaultID: 7, vaultName: "Photos", remoteID: 2, remote: "b2", bucket: "photos-b2", started: false,
              blockers: blockers.map { .init(code: $0, message: "server says \($0)") },
              plan: .init(files: 1200, bytes: 80_000_000_000, held: held,
                          diskOnly: .init(files: diskOnly, bytes: 5, paths: []),
                          onlyCopy: .init(files: onlyCopy, bytes: 3, paths: ["/a", "/b"].suffix(Int(min(2, onlyCopy)))),
                          unreadable: unreadable, onlyArchived: .init(files: archived, bytes: 3, paths: []),
                          trash: .init(files: trash, bytes: 1, paths: []), versions: versions, fetchCost: fetchCost,
                          currency: currency, unpriced: nil))
    }

    /// Worth: the report starts nothing, and says what stands in the way with something to do about each, for the
    /// choices as made: a file that can't be fetched now isn't offered as a download again.
    @Test func removalProblemsFollowTheReportAndTheChoices() throws {
        #expect(try Self.json(BucketRemovalChoices().reportPayload(vaultID: 7, bucketID: 2))
            == ["vault_id": 7, "remote_id": 2, "fetch_first": false, "archived_ok": false])

        let only = Self.removal(blockers: ["only_copy"], onlyCopy: 14, trash: 1, versions: 3)
        let report = BucketRemovalReport(only, choices: .init(), isPaused: false)
        #expect(!report.isPossible && report.problems.map(\.kind) == [.onlyCopy, .trash, .versions])
        #expect(report.problems[0].paths == ["/a", "/b"] && report.problems[0].more == 12)
        #expect(report.fetchOffer?.contains("14 files") == true && report.archivedOffer == nil)

        let unreadable = Self.removal(blockers: ["only_copy"], onlyCopy: 14, unreadable: 14)
        let fetched = BucketRemovalChoices(fetchFirst: true)
        let blocked = BucketRemovalReport(unreadable, choices: fetched, isPaused: false).problems
        #expect(blocked.map(\.kind) == [.unreadable] && blocked[0].advice.contains("vh fs restore"))
        #expect(BucketRemovalReport(unreadable, choices: fetched, isPaused: true).problems[0].advice.contains("Resume it"))

        let both = BucketRemovalReport(Self.removal(blockers: ["fetch_no_space", "only_archived_copies"], archived: 1),
                                       choices: fetched, isPaused: false)
        #expect(both.problems.map(\.kind) == [.noSpace, .archived] && both.archivedOffer != nil)

        #expect(BucketRemovalReport(Self.removal(), choices: .init(), isPaused: false).isPossible)
    }

    /// Worth: a blocker this version has no words for (or whose plan names nothing) still shows, in the server's
    /// sentence, beside the known ones: the button is off and the person must see why.
    @Test func everyBlockerShows() {
        let report = BucketRemovalReport(Self.removal(blockers: ["fetch_no_space", "legal_hold", "only_copy"]),
                                         choices: .init(), isPaused: false)
        #expect(report.problems.map(\.title) == ["The files don't fit on the server", "server says legal_hold",
                                                 "server says only_copy"])
    }

    /// Worth: the download's cost is the server's figure or not known.
    @Test func theDownloadsCostIsKnownOrNot() {
        func cost(_ text: String?, _ currency: String?) -> Decimal? {
            BucketRemovalReport(Self.removal(onlyCopy: 1, fetchCost: text, currency: currency), choices: .init(),
                                isPaused: false).fetchCost
        }
        #expect(cost("0.03", "USD") == Decimal(string: "0.03"))
        #expect(cost(nil, "USD") == nil && cost("0.03", nil) == nil)
    }

    // MARK: While a removal runs

    private static func status(_ state: String, removal: Bool = true, abortAt: Int64? = nil,
                               progress: WsModel.VaultRemoteProgress? = nil) -> WsModel.VaultRemoteStatus {
        .init(vaultID: 7, vaultName: "Photos", type: "s3", remote: "removing:\(state)",
              detach: .init(state: state, mode: "hydrate",
                            removal: removal ? .value(.init(remoteID: 2, name: "b2", fetchFirst: true, archivedOk: false))
                                : .null,
                            bucket: "photos-b2", startedAt: 1, attempts: 1, doneAt: state == "done" ? 9 : nil,
                            abortedAt: state == "aborted" ? 8 : nil, abortRequestedAt: abortAt,
                            items: .init(filesPending: 0, filesVerified: 0, filesFailed: 0, filesFetched: 0, envelopes: 0,
                                         envelopesCopied: 0), lastError: nil),
              progress: progress,
              items: .init(filesPending: 0, filesSent: 0, filesFailed: 0, envelopes: 0, metadataObjects: 0, orphans: 0))
    }

    /// Worth: a stopped removal is taken up again from exactly what the person chose then, and
    /// only a removal that stopped can be resumed or, before the switch, given up.
    @Test func aRemovalIsResumedWithTheSameChoices() throws {
        let stopped = try #require(BucketOperation(Self.status("failed")))
        #expect(stopped.isStopped && stopped.canAbort && stopped.badge == "Removing a bucket, stopped")
        let resumed = try #require(stopped.resumable)
        #expect(resumed.remoteID == 2 && resumed.choices == BucketRemovalChoices(fetchFirst: true, archivedOk: false))

        let running = try #require(BucketOperation(Self.status("hydrating")))
        #expect(running.canAbort && running.resumable == nil)
        #expect(BucketOperation(Self.status("cutover"))?.canAbort == false)
        #expect(BucketOperation(Self.status("verifying", abortAt: 5))?.canAbort == false)
        #expect(BucketOperation(Self.status("failed", removal: false))?.resumable == nil)
        #expect(BucketOperation(Self.status("done")) == nil && BucketOperation(nil) == nil)

        #expect(BucketRemovalOutcome(Self.status("done"))?.removed == true)
        #expect(BucketRemovalOutcome(Self.status("aborted"))?.at == 8)
        #expect(BucketRemovalOutcome(Self.status("done", removal: false)) == nil)
    }

    /// Worth: progress the server doesn't know is unknown, not 0%.
    @Test func unknownProgressHasNoShare() {
        func share(_ files: Int64, _ filesDone: Int64, _ bytes: Int64, _ bytesDone: Int64) -> Double? {
            BucketOperation(Self.status("hydrating", progress: .init(
                phase: "hydrating", filesTotal: files, filesDone: filesDone, bytesTotal: bytes, bytesDone: bytesDone,
                passes: 1, updatedAt: 1)))?.share
        }
        #expect(BucketOperation(Self.status("hydrating"))?.share == nil)
        #expect(share(0, 0, 0, 0) == nil)
        #expect(share(4, 1, 0, 0) == 0.25)
        #expect(share(4, 1, 10, 5) == 0.5)
    }

    // MARK: Approval

    private final class Flag: Sendable {
        private let state = Mutex(false)
        var value: Bool {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    static let context = ApprovalContext(nodeID: "node", serverSPKISHA256: Data(repeating: 1, count: 32),
                                         deviceSPKISHA256: Data(repeating: 2, count: 32))

    /// A node that wants an approval for `target` before it answers `command`.
    static func node(_ command: String, asks target: String, answer: JSONValue) -> ScriptedNode {
        let node = ScriptedNode()
        let approved = Flag()
        node.answer(command) { _ in
            approved.value ? .ok(answer) : .fail(.stepUpRequired(
                WsStepUp(family: "keys", target: target, methods: ["device_approval"]), message: "Approve it."))
        }
        let challenge = Data(repeating: 3, count: 32)
        node.answer("device.approval.challenge") { _ in
            let payload = DeviceApproval.payload(context, challenge: challenge, family: "keys", target: target,
                                                 expiresAt: 1_798_761_600)!
            return .ok(["challenge_id": "c1", "challenge": .string(challenge.hex),
                        "payload_b64": .string(payload.base64EncodedString()), "family": "keys",
                        "target": .string(target), "expires_at": 1_798_761_600])
        }
        node.answer("device.approval.submit") { _ in
            approved.value = true
            return .ok(["family": "keys", "target": .string(target), "expires_at": 1_798_761_900])
        }
        return node
    }

    /// Worth: removing sends the name as typed and is answered by one approval for this vault; a target naming
    /// another vault is never signed, and without an approval key nothing is sent again.
    @Test func removingIsApprovedForThisVaultOnly() async throws {
        let answer = try Self.json(Self.removal())
        var payload = BucketRemovalChoices().reportPayload(vaultID: 7, bucketID: 2)
        payload.confirm = .value("Photos")

        let node = Self.node("vault.remote.remove", asks: "vault.remote.remove:7", answer: answer)
        let outcome = await BucketCommands(node, vaultID: 7).remove(payload, signer: SoftwareApprovalKey(),
                                                                    context: Self.context)
        guard case .done = outcome else { throw TestFailure("\(outcome)") }
        #expect(node.payloads(of: "vault.remote.remove").map { $0["confirm"] } == ["Photos", "Photos"])

        let other = Self.node("vault.remote.remove", asks: "vault.remote.remove:70", answer: answer)
        guard case .failed = await BucketCommands(other, vaultID: 7).remove(payload, signer: SoftwareApprovalKey(),
                                                                            context: Self.context)
        else { throw TestFailure("another vault's target was accepted") }
        #expect(other.count(of: "device.approval.challenge") == 0)

        let keyless = Self.node("vault.remote.remove", asks: "vault.remote.remove:7", answer: answer)
        guard case .needsApprovalKey = await BucketCommands(keyless, vaultID: 7).remove(payload, signer: nil, context: nil)
        else { throw TestFailure("a Mac without an approval key must be told so") }
        #expect(keyless.count(of: "vault.remote.remove") == 1)
    }

    /// Worth: only the second step of adding carries `start`, and a refusal comes back with its code so it gets its
    /// words.
    @Test func addingStartsOnlyThroughTheApprovedCommand() async throws {
        let node = ScriptedNode()
        node.answer("vault.remote.add") { _ in .refuse("Not empty.", code: "bucket_not_empty") }
        let payload = Ws.Vault.Remote.Add.Payload(vaultID: 7, apiKeyID: 2, bucket: "photos-b2", start: false)
        guard case .refused(let error) = await BucketCommands(node, vaultID: 7).add(payload, signer: nil, context: nil)
        else { throw TestFailure("not refused") }
        #expect(node.payloads(of: "vault.remote.add").map { $0["start"] } == [true])
        #expect(BucketRefusal(error, vaultID: 7)?.text.hasPrefix("This bucket isn't empty") == true)
    }

    // MARK: Tiers

    /// Worth: the one-bucket forms, which older servers also get, keep offering only what those servers take, while a
    /// bucket's own tiers include the archives with their price in time.
    @Test func bucketTiersDontWidenTheOlderForms() {
        #expect(VaultStorageDraft.tiers(provider: "AWS")?.count == 3)
        #expect(BucketTier.choices(provider: "AWS")?.count == 8)
        #expect(BucketTier.choices(provider: "Backblaze B2") == nil)
        #expect(BucketTier.title("standard_ia", provider: "AWS") == "Standard-IA")
        #expect(BucketTier.title("cold", provider: "AWS") == "cold")
        #expect(BucketTier.title(nil, provider: nil) == "Provider default")
        #expect(BucketTier.isArchive("glacier") && !BucketTier.isArchive("glacier_ir") && !BucketTier.isArchive(nil))
        // A tier that has to be restored is an archive, and the other way round.
        for tier in BucketTier.choices(provider: "AWS") ?? [] {
            #expect((tier.restoreWait != nil) == BucketTier.isArchive(tier.id))
            #expect(tier.minimumDays.map { tier.hint?.contains("\($0) days") == true } ?? true)
        }
    }
}
