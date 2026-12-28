import Foundation
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// Vault Settings (#131, server #537): the forms' patches carry only what changed, unfinished-upload cleanup says
/// why it can't be changed (older node, provider, bucket, role), and a retention the daemon calls shorter is resent
/// only once the person accepts the daemon's question. The daemon validates and authorizes; these tests stay on the
/// client's own decisions, against an in-memory node (``ScriptedNode``).
@MainActor @Suite(.timeLimit(.minutes(1))) struct VaultSettingsTests {
    // MARK: Samples

    private static func vault(_ changes: [String: JSONValue] = [:]) throws -> WsModel.Vault {
        guard case .object(var members) = Samples.vault(id: 7, name: "Photos") else { throw TestFailure("not an object") }
        for (key, value) in changes { members[key] = value }
        return try decode(.object(members))
    }

    /// A recovery status; `multipart` is the provider's `abort_incomplete_multipart_days` (absent when nil: an older
    /// node).
    nonisolated static func statusJSON(mode: String = "provider_versioning", retention: Int64? = 90,
                                   bucketState: String = "managed", multipart: JSONValue? = 7) -> JSONValue {
        var provider: [String: JSONValue] = [
            "bucket": "photos", "bucket_state": .string(bucketState), "checked_at": .null,
            "effective_noncurrent_days": .null, "enabled_at": .null, "enabled_by_vaulthalla": true,
            "foreign_noncurrent_rules": [], "mfa_delete": .null, "object_lock": .null, "provider": "Backblaze B2",
            "region": .null, "retention_days": retention.map { .integer($0) } ?? .null,
            "retention_mode": retention == nil ? "unset" : "days", "settled": true, "settles_at": .null,
            "status": "enabled", "storage_class": .null, "supported": true, "unsupported_reason": "", "warnings": [],
        ]
        if let multipart { provider["abort_incomplete_multipart_days"] = multipart }
        let usage: JSONValue = ["count": 0, "plaintext_bytes": 0, "stored_bytes": 0]
        return [
            "backlog": ["failing": 0, "last_error": .null, "oldest_pending_at": .null, "pending_bytes": 0,
                        "pending_versions": 0],
            "cost_alert_monthly": .null,
            "local_versioning": ["enabled": false, "keep_last": .null, "max_age_days": .null, "quota_bytes": .null],
            "mode": .string(mode), "provider": .object(provider), "retained_key_versions": [],
            "snapshot_quota_bytes": .null, "snapshots": usage, "vault_id": 7, "versions": usage, "warnings": [],
        ]
    }

    private static func status(mode: String = "provider_versioning", retention: Int64? = 90,
                               bucketState: String = "managed", multipart: JSONValue? = 7) throws -> WsModel.RecoveryStatus {
        try decode(statusJSON(mode: mode, retention: retention, bucketState: bucketState, multipart: multipart))
    }

    private static func decode<T: Decodable>(_ json: JSONValue) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(json))
    }

    private static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    // MARK: General and sync

    /// Worth: saving the general form never re-sends an untouched setting: a re-sent quota or owner can trip a check
    /// the person didn't ask for, and an emptied FUSE name must clear it rather than send "".
    @Test func generalPatchCarriesOnlyChanges() throws {
        let saved = try Self.vault(["quota": .integer(1_610_612_736), "fuse_name": "pics"])   // 1.5 GiB
        var draft = VaultGeneralDraft(saved)
        #expect(draft.quota.amount == "1536" && draft.quota.unit == .mib)
        #expect(draft.payload(saved: saved) == nil)

        draft.name = "  Pictures "
        draft.fuseName = ""
        draft.isActive = false
        let payload = try #require(draft.payload(saved: saved))
        let sent = try Self.json(payload)
        #expect(sent == ["id": 7, "name": "Pictures", "fuse_name": .null, "is_active": false])

        draft = VaultGeneralDraft(saved)
        draft.quota.amount = ""
        #expect(try Self.json(try #require(draft.payload(saved: saved))) == ["id": 7, "quota": 0])
        draft.quota = SizeEntry(bytes: 2_000_000_000_000)
        #expect(try Self.json(try #require(draft.payload(saved: saved))) == ["id": 7, "quota": 2_000_000_000_000])
        draft.slug = "No Caps"
        #expect(draft.problem != nil)
    }

    /// Worth: the daemon's interval text ("5m 0s") reads as the same schedule, so an untouched sync form sends
    /// nothing, and custom request limits are never overwritten by a preset the person didn't pick.
    @Test func syncPatchKeepsUntouchedPolicy() throws {
        let policy: WsModel.RemoteSyncPolicy = try Self.decode([
            "id": 1, "vault_id": 7, "interval": "5m 0s", "enabled": true, "last_sync_at": "", "last_success_at": "",
            "created_at": "", "updated_at": "", "strategy": "cache", "conflict_policy": "ask",
            "s3_request_budget": ["list_requests": 5, "head_requests": .null, "get_requests": .null,
                                  "put_requests": .null, "copy_requests": .null, "delete_requests": .null,
                                  "downloaded_bytes": .null],
            "max_remote_index_age_seconds": 86_400,
        ])
        var draft = VaultSyncDraft(policy)
        #expect(draft.intervalSeconds == 300 && draft.guardrails == .custom)
        #expect(draft.patch(saved: policy) == nil)

        draft.intervalSeconds = 3600
        draft.maxIndexAge = ""
        #expect(try Self.json(try #require(draft.patch(saved: policy))) == ["interval": 3600,
                                                                             "max_remote_index_age_seconds": .null])
        draft.guardrails = .unlimited
        let budget = try Self.json(try #require(draft.patch(saved: policy)?.s3RequestBudget))
        #expect(budget["list_requests"] == .null && budget["downloaded_bytes"] == .null)
    }

    /// Worth: the presets capped downloads at 1, 10 and 100 GiB before sizes counted in 1000. Such a vault still shows its
    /// preset and keeps its cap to the byte; a preset somebody picks caps at 1, 10 or 100 GB.
    @Test func anEarlierDownloadCapIsStillItsPreset() throws {
        func policy(_ bytes: Int64) throws -> WsModel.RemoteSyncPolicy {
            try Self.decode([
                "id": 1, "vault_id": 7, "interval": "5m 0s", "enabled": true, "last_sync_at": "", "last_success_at": "",
                "created_at": "", "updated_at": "", "strategy": "cache", "conflict_policy": "ask",
                "s3_request_budget": ["list_requests": 100, "head_requests": 1000, "get_requests": 1000, "put_requests": 1000,
                                      "copy_requests": 100, "delete_requests": 1000, "downloaded_bytes": .integer(bytes)],
                "max_remote_index_age_seconds": .null,
            ])
        }
        for bytes in [10 << 30, 10_000_000_000] as [Int64] {
            let saved = try policy(bytes)
            var draft = VaultSyncDraft(saved)
            #expect(draft.guardrails == .balanced && draft.patch(saved: saved) == nil)
            draft.guardrails = .bulk
            #expect(draft.patch(saved: saved)?.s3RequestBudget?.downloadedBytes == .value(100_000_000_000))
        }
        #expect(VaultSyncDraft.preset(try policy(11_000_000_000).s3RequestBudget) == .custom)
    }

    // MARK: Unfinished-upload cleanup

    /// Worth: each reason the cleanup can't be changed here is told apart (older node, provider, bucket, role), and
    /// a node without the setting is never sent it.
    @Test func multipartCleanupAvailability() throws {
        #expect(MultipartCleanupState(try Self.status(multipart: nil), isS3: true, canConfigureUpstream: true)
            == .olderNode)
        let notApplicable = MultipartCleanupState(try Self.status(multipart: .null), isS3: false,
                                                  canConfigureUpstream: true)
        #expect(notApplicable.availability.reason?.contains("S3, R2 and Backblaze B2") == true)
        let unmanaged = MultipartCleanupState(try Self.status(bucketState: "unmanaged"), isS3: true,
                                              canConfigureUpstream: true)
        #expect(unmanaged == .readOnly(days: 7, reason: "Needs a bucket Vaulthalla manages or has adopted."))
        let denied = MultipartCleanupState(try Self.status(), isS3: true, canConfigureUpstream: false)
        #expect(denied.availability.reason?.contains("admin.upstream.configure") == true)
        #expect(MultipartCleanupState(try Self.status(multipart: 0), isS3: true, canConfigureUpstream: true)
            == .editable(days: 0))

        // An older node: the draft starts at the default, but nothing is sent even when it is edited.
        let older = try Self.status(multipart: nil)
        var draft = VaultRecoveryDraft(older)
        draft.multipartDays = "30"
        #expect(draft.payload(saved: older, multipartEditable: false) == nil)
    }

    /// Worth: Off is sent as 0 (the daemon's "remove Vaulthalla's rule"), days outside 1–365 never leave the form,
    /// and a saved Off reads back as Off with the default ready to turn on.
    @Test func multipartCleanupDaysAndOff() throws {
        let saved = try Self.status(multipart: 7)
        var draft = VaultRecoveryDraft(saved)
        #expect(draft.multipartOn && draft.multipartDays == "7")
        #expect(draft.payload(saved: saved, multipartEditable: true) == nil)

        draft.multipartOn = false
        #expect(try Self.json(try #require(draft.payload(saved: saved, multipartEditable: true)))
            == ["vault_id": 7, "abort_incomplete_multipart_days": 0])

        draft.multipartOn = true
        draft.multipartDays = "366"
        #expect(draft.multipartProblem != nil)
        #expect(draft.payload(saved: saved, multipartEditable: true) == nil)

        let off = VaultRecoveryDraft(try Self.status(multipart: 0))
        #expect(!off.multipartOn && off.multipartDays == "7")
    }

    /// A status whose provider reports the cleanup's bucket state (server #549); nil members are left out.
    private static func status(multipart: JSONValue? = 7, applied: JSONValue?, reason: JSONValue? = nil) throws
        -> WsModel.RecoveryStatus {
        guard case .object(var root) = statusJSON(multipart: multipart), case .object(var provider)? = root["provider"]
        else { throw TestFailure("not an object") }
        if let applied { provider["abort_incomplete_multipart_applied"] = applied }
        if let reason { provider["abort_incomplete_multipart_reason"] = reason }
        root["provider"] = .object(provider)
        return try decode(.object(root))
    }

    /// Worth: the line under the setting tells "on the bucket" from "not yet, and why" in the server's words, and says
    /// nothing for an older node, a cleared report or the cleanup turned off.
    @Test func multipartCleanupBucketState() throws {
        #expect(MultipartCleanupBucketState(try Self.status(applied: true, reason: .null)) == .applied)
        #expect(MultipartCleanupBucketState(try Self.status(applied: true))?.text == "Applied to the bucket.")

        let pending = MultipartCleanupBucketState(try Self.status(
            applied: false, reason: "Vaulthalla applies it at its next maintenance pass (within 15 minutes)"))
        #expect(pending == .notApplied(reason: "Vaulthalla applies it at its next maintenance pass (within 15 minutes)."))
        #expect(pending?.text == "Not applied yet: Vaulthalla applies it at its next maintenance pass (within 15 minutes).")
        let noKey = MultipartCleanupBucketState(try Self.status(applied: false,
                                                                reason: "the vault's API key no longer exists"))
        #expect(noKey?.text == "Not applied yet: The vault's API key no longer exists.")
        #expect(MultipartCleanupBucketState(try Self.status(applied: false, reason: .null))?.text == "Not applied yet.")

        #expect(MultipartCleanupBucketState(try Self.status(applied: nil)) == nil)                 // older node
        #expect(MultipartCleanupBucketState(try Self.status(applied: .null)) == nil)
        #expect(MultipartCleanupBucketState(try Self.status(multipart: 0, applied: false, reason: "x")) == nil)
        #expect(MultipartCleanupBucketState(try Self.status(multipart: .null, applied: .null)) == nil)
    }

    // MARK: Retention and the cost disclosure

    /// Worth: a retention change on an active bucket sends only the retention (the console's patch), turning
    /// versioning on carries the mode and the disclosure's token with exactly the acknowledgements ticked, and an
    /// unpriced report always asks for its own acknowledgement.
    @Test func retentionAndDisclosurePayloads() throws {
        let active = try Self.status()
        var draft = VaultRecoveryDraft(active)
        #expect(draft.retention == "90d")
        draft.retention = "30d"
        #expect(try Self.json(try #require(draft.payload(saved: active, multipartEditable: true)))
            == ["vault_id": 7, "provider_retention": "30d"])

        // An active bucket without a retention can still save other settings; only turning versioning on needs one.
        #expect(VaultRecoveryDraft(try Self.status(retention: nil)).retentionProblem == nil)

        let off = try Self.status(mode: "off", retention: nil)
        draft = VaultRecoveryDraft(off)
        draft.mode = "provider_versioning"
        #expect(draft.retentionProblem != nil)
        draft.retention = "indefinite"
        #expect(draft.entersProviderVersioning(saved: off))
        let base = try #require(draft.payload(saved: off, multipartEditable: true))
        let enabling = VaultRecoveryDraft.enabling(base, token: "tok", acknowledged: [
            RecoveryConfirmation.disclosure, RecoveryConfirmation.unpriced])
        #expect(try Self.json(enabling) == ["vault_id": 7, "mode": "provider_versioning",
                                            "provider_retention": "indefinite", "disclosure_token": "tok",
                                            "accept_unpriced": true])

        let disclosure = WsModel.RecoveryDisclosure(
            report: try Self.unpricedReport(), consequences: [],
            requiredAcknowledgements: [RecoveryConfirmation.adoption], token: "tok")
        #expect(VaultRecoveryDraft.acknowledgements(disclosure)
            == [RecoveryConfirmation.disclosure, RecoveryConfirmation.adoption, RecoveryConfirmation.unpriced])
    }

    /// Worth: shortening retention is sent once, the daemon's question comes back in its words, declining sends
    /// nothing more and keeps the saved status, and only an accepted question resends, with the acceptance.
    @Test func retentionShorteningWaitsForTheServersConfirmation() async throws {
        let node = ScriptedNode()
        let store = NodeQueries(transport: node, clock: SteppedClock())
        let current = Shared(Self.statusJSON())
        node.answer("vault.recovery.status") { _ in .ok(["status": current.value]) }
        node.answer("vault.recovery.update") { payload in
            guard payload["accept_retention_shortening"]?.boolValue == true else {
                return .refuse("Versions older than 30 days are deleted sooner.", code: "recovery_retention_shorten")
            }
            current.value = Self.statusJSON(retention: 30)
            return .ok(["status": current.value])
        }
        let status = store.query(Ws.Vault.Recovery.Status.self, .init(vaultID: 7))
        await status.refresh()
        let saved = try #require(status.value?.status)

        var draft = VaultRecoveryDraft(saved)
        draft.retention = "30d"
        let payload = try #require(draft.payload(saved: saved, multipartEditable: true))
        let update = NodeMutation(Ws.Vault.Recovery.Update.self, on: store, invalidating: ["vault.recovery"])

        let first = await update.run(payload)
        #expect(first == nil)
        #expect(update.confirmation?.message == "Versions older than 30 days are deleted sooner.")
        #expect(update.confirmation?.confirmation?.acceptField == "accept_retention_shortening")
        // Declined: nothing else is sent and the saved status stands.
        update.confirmation = nil
        #expect(node.count(of: "vault.recovery.update") == 1)
        #expect(!status.isStale)
        #expect(status.value?.status.provider.retentionDays == 90)

        // Asked again and accepted: resent with the acceptance, and the status is read again.
        let again = await update.run(payload)
        #expect(again == nil && update.confirmation != nil)
        let accepted = await update.confirm()
        #expect(accepted?.status.provider.retentionDays == 30)
        let sent = node.payloads(of: "vault.recovery.update")
        // Refused, refused (asked again), then the accepted resend: the data layer resends the refused payload and
        // sets the acceptance when the daemon asks the accepted question again.
        #expect(sent.count == 4)
        #expect(sent.dropLast().allSatisfy { $0["accept_retention_shortening"] == nil })
        #expect(sent.last?["accept_retention_shortening"]?.boolValue == true)
        #expect(sent.last?["abort_incomplete_multipart_days"] == nil)
        #expect(status.isStale)
    }

    /// The contract's minimal cost report, unpriced.
    private static func unpricedReport() throws -> WsModel.RecoveryCostReport {
        let text = #"{"accumulation":[],"alert":{"exceeded":false,"threshold":null},"assumptions":[],"bucket":null,"catalog":{"age_seconds":null,"note":null,"source":null,"stale":false,"verified":true,"version":null},"computed_at":null,"confidence":"low","confidence_reasons":[],"currency":null,"current":{"bytes":1,"monthly_storage":null,"objects":1},"current_month_projected":{"basis":"x","expected":null,"high":null,"low":null,"reason":null},"current_month_to_date":{"basis":"x","expected":null,"high":null,"low":null,"reason":null},"history":{"delete_markers":0,"inventoried_at":null,"known_noncurrent_bytes":0,"known_noncurrent_versions":0,"unaccounted_history":false,"unknown_size_versions":0},"observation":{"copy_requests":0,"delete_requests":0,"deleted_bytes":0,"deleted_objects":0,"first_day":null,"first_put_objects":0,"get_requests":0,"last_day":null,"list_requests":0,"overwrite_objects":0,"overwritten_bytes":0,"overwritten_bytes_per_day":"0","put_requests":0,"sufficient":false,"uploaded_bytes":0,"window_days":0},"phase":"pre_activation","pre_activation_monthly":{"basis":"x","expected":null,"high":null,"low":null,"reason":null},"priced":false,"projected_monthly":{"basis":"x","expected":null,"high":null,"low":null,"reason":null},"provider":null,"recovery_per_gb":{"basis":"x","expected":null,"high":null,"low":null,"reason":null},"recovery_per_object":{"basis":"x","expected":null,"high":null,"low":null,"reason":null},"region":null,"retention":null,"scenarios":[],"storage_class":null,"unmodeled":[],"unpriced_reason":"no catalog","vault_id":7}"#
        return try JSONDecoder().decode(WsModel.RecoveryCostReport.self, from: Data(text.utf8))
    }
}
