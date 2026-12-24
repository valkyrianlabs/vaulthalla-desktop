import Foundation
import Testing
import VHContract
import VHCore
import VHIdentity
@testable import VHNodes
import VHTransport

/// A local vault's first bucket against a live daemon (`vault.remote.attach`, 1.42 or later; design/interop-testing.md):
/// what Desktop says before the start agrees with what the server refuses, one approval starts it, and the vault ends
/// up in the bucket. Skipped unless `VH_LIVE_NODE` and `VH_LIVE_S3` are set: `VH_LIVE_S3` is an S3 test server as the
/// daemon reaches it, one that takes any credential (moto). Never point it at a real provider.
@Suite(.enabled(if: LiveNode.isConfigured && LiveNode.objectStorage != nil,
                "set VH_LIVE_NODE=<host:port> and VH_LIVE_S3=<url of an S3 test server> to run against a live daemon"),
       .serialized, .timeLimit(.minutes(5)))
struct LiveBucketAttachTests {
    private static let run = String(UUID().uuidString.prefix(8)).lowercased()

    private struct Mac {
        var session: NodeSession
        var signer: SoftwareApprovalKey
        var context: ApprovalContext

        func attach(_ vaultID: Int64, _ draft: NewBucketDraft, acceptUnpriced: Bool = false, approves: Bool = true) async throws
            -> BucketCommands.Outcome<WsModel.VaultRemoteStatus>
        {
            let payload = try #require(draft.attachPayload(vaultID: vaultID, acceptUnpriced: acceptUnpriced))
            return await BucketCommands(session, vaultID: vaultID).attach(payload, signer: approves ? signer : nil,
                                                                          context: approves ? context : nil)
        }

        func status(_ vaultID: Int64) async throws -> WsModel.VaultRemoteStatus {
            try #require(try await session.send(Ws.Vault.Remote.Status.self,
                                                payload: .init(vaultID: .value(vaultID))).vaults.first)
        }

        /// The status once `done` says so, asked every half second.
        func status(_ vaultID: Int64, until done: (WsModel.VaultRemoteStatus) -> Bool) async throws
            -> WsModel.VaultRemoteStatus
        {
            for _ in 0..<180 {
                let status = try await status(vaultID)
                if done(status) { return status }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw LiveFailure("still \(try await status(vaultID))")
        }

        func backUpKey(_ vaultID: Int64) async throws {
            let keys = VaultKeyCommands(session)
            let export: ExportedVaultKeys
            do {
                export = try await keys.export(vaultID: vaultID)
            } catch .stepUpRequired(let stepUp, _) {
                try #require(stepUp.target == "vault.keys.export:\(vaultID)")
                _ = try await DeviceApproval.approve(stepUp, signer: signer, context: context, via: session)
                export = try await keys.export(vaultID: vaultID)
            }
            let current = try #require(export.versions.first { $0.version == export.currentVersion })
            _ = try await keys.confirm(vaultID: vaultID, version: current.version, keyCheck: current.keyCheck)
        }

        func refusedBefore(_ vaultID: Int64) async throws -> BucketRefusal? {
            .knownBeforeAttaching(try await VaultKeyCommands(session).status(vaultID: vaultID).first, vaultID: vaultID)
        }
    }

    private static func makeVault(_ name: String, files: Int) async throws -> Int64 {
        let vh = "\(LiveNode.runDirectory)/vh-admin"
        try await LiveNode.vh(["vault", "create", name, "--local"], admin: true)
        let listed = try await LiveNode.vhJSON(["vault", "list"], admin: true)
        let rows = listed.arrayValue ?? listed["vaults"]?.arrayValue ?? []
        let id = try #require(rows.first { $0["name"]?.stringValue == name }?["id"]?.integerValue, "\(listed)")
        for file in 0..<files {
            _ = try await LiveNode.remote(["sh", "-c", "head -c 300000 /dev/urandom | \(vh) fs put \(id) - /file-\(file).bin"])
        }
        return id
    }

    private static func makeBucket(_ name: String, object: Bool = false) async throws -> String {
        let bucket = "vh-live-\(run)-\(name)"
        let url = "\(try #require(LiveNode.objectStorage))/\(bucket)"
        _ = try await LiveNode.remote(["curl", "-sf", "-X", "PUT", url])
        // Versioned: moto ignores If-Match on an upload, and the vault's index needs one or the other.
        _ = try await LiveNode.remote([
            "curl", "-sf", "-X", "PUT", "-H", "Content-Type: application/xml", "\(url)?versioning", "--data",
            "<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Status>Enabled</Status></VersioningConfiguration>",
        ])
        if object { _ = try await LiveNode.remote(["curl", "-sf", "-X", "PUT", "--data", "x", "\(url)/already-here"]) }
        return bucket
    }

    private static func words(_ outcome: BucketCommands.Outcome<WsModel.VaultRemoteStatus>, _ vaultID: Int64) throws
        -> BucketRefusal
    {
        guard case .refused(let error) = outcome else { throw LiveFailure("not refused: \(outcome)") }
        return try #require(BucketRefusal(error, vaultID: vaultID), "no words for \(error)")
    }

    private static func withMac(_ body: (Mac, _ credential: Int64) async throws -> Void) async throws {
        let endpoint = try LiveNode.requireEndpoint()
        try await LiveKeychain.withKeys { keys in
            let signer = SoftwareApprovalKey()
            let paired = try await LiveLink.pair(keys, tag: "live-bucket", name: "bucket", endpoint: endpoint,
                                                 run: LiveNode.runDirectory, approvalKey: signer)
            guard case .paired(let pin, let deviceID, _) = paired.node.pairing, let nodeID = paired.node.serverNodeID
            else { throw LiveFailure("not paired") }
            let session = NodeSession(node: paired.node, keys: keys, configuration: .init())
            let events = Recorder(session.events)
            await session.start()
            try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil)
            let added = try await session.send(Ws.Storage.ApiKey.Add.self, payload: .init(
                name: "S3 test server \(UUID().uuidString.prefix(6))", provider: .aws, accessKey: .value("testing"),
                secretAccessKey: .value("testing"), endpoint: .value(try #require(LiveNode.objectStorage)), region: "us-east-1"))
            try await body(Mac(session: session, signer: signer, context: ApprovalContext(
                nodeID: nodeID, serverSPKISHA256: pin, deviceSPKISHA256: Data(hexString: deviceID))), added.apiKey.apiKeyID)
            await session.stop()
            try await LiveNode.vh(["device", "revoke", paired.deviceID], admin: true)
        }
    }

    /// The whole way: each thing in the way is refused before an approval is asked for, with words; without a price it
    /// stops and is resumed from what the status says; afterwards the vault is in the bucket with every file on disk.
    @Test func aLocalVaultMovesToAnArchiveBucket() async throws {
        try await Self.withMac { mac, credential in
            let queries = await MainActor.run { NodeQueries(transport: mac.session) }
            let negotiated = await mac.session.nodeProtocol
            #expect(await MainActor.run { queries.protocolChanged(negotiated); return queries.attachesBuckets })

            let vault = try await Self.makeVault("attach-\(Self.run)", files: 3)
            var draft = NewBucketDraft()
            draft.apiKeyID = credential
            draft.bucket = try await Self.makeBucket("archive")
            draft.storageTier = "deep_archive"

            // 1. No backup of the key: Desktop knows it, and the server says the same, without asking for an approval.
            #expect(try await mac.refusedBefore(vault)?.place == .recoveryKeys)
            #expect(try Self.words(try await mac.attach(vault, draft, approves: false), vault).place == .recoveryKeys)
            try await mac.backUpKey(vault)
            #expect(try await mac.refusedBefore(vault) == nil)

            // 2. Buckets it can't have, also before an approval.
            var wrong = draft
            wrong.bucket = try await Self.makeBucket("full", object: true)
            #expect(try Self.words(try await mac.attach(vault, wrong, approves: false), vault)
                == BucketRefusal(code: "bucket_not_empty", vaultID: vault))
            wrong.bucket = "vh-live-\(Self.run)-nowhere"
            let nowhere = try await mac.attach(vault, wrong, approves: false)
            #expect(try Self.words(nowhere, vault).keepsServerWords)
            let key = try await mac.session.send(Ws.Storage.ApiKey.Get.self, payload: .init(id: credential)).apiKey
            guard case .refused(let error) = nowhere else { throw LiveFailure("\(nowhere)") }
            #expect(BucketAccessProblem(error, bucket: wrong.bucket, credential: key)?.reason == .missing, "\(error)")
            #expect(BucketOperation(try await mac.status(vault)) == nil, "a refusal left something behind")

            // 3. Without an approval key it is asked for, and nothing starts.
            let asked = try await mac.attach(vault, draft, approves: false)
            guard case .needsApprovalKey = asked else { throw LiveFailure("no approval asked for: \(asked)") }
            #expect(BucketOperation(try await mac.status(vault)) == nil)

            // 4. No price, not accepted: it stops before it uploads anything.
            let started = try await mac.attach(vault, draft)
            guard case .done = started else { throw LiveFailure("not started: \(started)") }
            let stopped = try await mac.status(vault) { $0.attach?.state == "failed" }
            let operation = try #require(BucketOperation(stopped))
            #expect(operation.unpriced?.isEmpty == false && operation.error == nil, "\(String(describing: stopped.attach))")
            #expect(operation.attachDraft == draft && stopped.items.filesSent == 0)
            print("[live] unpriced: \(operation.unpriced ?? "")")

            // 5. Resumed as it was started, with the unknown cost accepted, to the end.
            let resumed = try await mac.attach(vault, try #require(operation.attachDraft), acceptUnpriced: true)
            guard case .done = resumed else { throw LiveFailure("not resumed: \(resumed)") }
            let done = try await mac.status(vault) { ["done", "failed"].contains($0.attach?.state) }
            #expect(done.attach?.state == "done", "\(String(describing: done.attach?.lastError))")
            #expect(BucketAttachOutcome(done) != nil && BucketOperation(done) == nil)

            // 6. What the vault is like afterwards.
            let detail = try await mac.session.send(Ws.Storage.Vault.Get.self, payload: .init(id: vault)).vault
            #expect(detail.type == "s3" && detail.bucketNames == [draft.bucket])
            #expect(detail.sync?.strategy == "cache")
            let buckets = try await mac.session.send(Ws.Vault.Remote.List.self, payload: .init(vaultID: vault)).remotes
            #expect(buckets.map(\.storageTier) == ["deep_archive"])
            let space = try await mac.session.send(Ws.Fs.Local.Status.self, payload: .init(vaultID: vault)).status
            #expect(space.onDisk.files == 3 && space.files.files == 3, "\(space)")
            print("[live] moved: \(detail.sync.map { "\($0.strategy)/\($0.conflictPolicy)" } ?? "no policy"), "
                + "\(space.onDisk.files) of \(space.files.files) files on disk")

            // 7. The bucket is taken now, and says so for another vault.
            let other = try await Self.makeVault("attach-other-\(Self.run)", files: 1)
            try await mac.backUpKey(other)
            #expect(try Self.words(try await mac.attach(other, draft, approves: false), other)
                == BucketRefusal(code: "bucket_in_use", vaultID: other))
        }
    }

    /// A move that stopped can be ended: the vault stays local and what was uploaded is gone.
    @Test func aStoppedMoveCanBeEnded() async throws {
        try await Self.withMac { mac, credential in
            let name = "attach-end-\(Self.run)"
            let vault = try await Self.makeVault(name, files: 1)
            try await mac.backUpKey(vault)
            var draft = NewBucketDraft()
            draft.apiKeyID = credential
            draft.bucket = try await Self.makeBucket("ended")
            let started = try await mac.attach(vault, draft)
            guard case .done = started else { throw LiveFailure("not started: \(started)") }
            _ = try await mac.status(vault) { $0.attach?.state == "failed" }

            let ended = await BucketCommands(mac.session, vaultID: vault).abort(confirm: name, signer: mac.signer,
                                                                               context: mac.context)
            guard case .done = ended else { throw LiveFailure("not ended: \(ended)") }
            let status = try await mac.status(vault) { $0.attach?.state == "aborted" }
            guard case .stopped? = BucketAttachOutcome(status) else { throw LiveFailure("\(status)") }
            #expect(status.type == "local")
            let left = try await LiveNode.remote(["curl", "-sf", "\(try #require(LiveNode.objectStorage))/\(draft.bucket)"])
            #expect(!left.contains("<Contents>"), "\(left)")
        }
    }
}
