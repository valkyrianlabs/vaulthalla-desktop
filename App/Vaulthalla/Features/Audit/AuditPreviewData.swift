#if DEBUG
import Foundation
import VHContract
import VHNodes
import VHTransport

/// PREVIEW DATA, DEBUG only: "Home lab"'s audit trail of 260 entries, filtered and paged as the server does it. `-VHDebugAudit` sets
/// what it shows: `empty` no entries, `nothing` a filter without a match, `search` words, `intact` and `broken` the check's answer,
/// `checking` one that doesn't end, `denied` a role that may not read it, `older` a server without it, `loading` no answer, `failed` a
/// refusal, `lost` a connection that ends, `stuck` older entries that don't come.
nonisolated enum AuditPreviewData: PreviewFeature {
    enum Scene: String { case full, empty, nothing, search, intact, broken, checking, denied, older, loading, failed, lost, stuck }

    static let scene = UserDefaults.standard.string(forKey: "VHDebugAudit").flatMap(Scene.init)

    /// Not in this server.
    static func lacks(_ command: String) -> Bool { scene == .older && command.hasPrefix("audit.") }

    static func hold(_ command: WsCommand) async throws(WsError) {
        switch (scene, command) {
        case (.loading, .auditList), (.checking, .auditVerify): try? await Task.sleep(for: .seconds(600))
        case (.failed, .auditList): throw .error("The database didn’t answer in time.")
        default: break
        }
    }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport) throws(WsError) -> Any? {
        switch command {
        case .authIsAuthenticated where scene == .denied:
            guard var session = try AccessPreviewData.answer(command, payload, from: transport) as? Ws.Auth.IsAuthenticated.Response else { return nil }
            session.user?.adminRole.permissions.removeAll { $0.qualified == "admin.audits.view" }
            return session
        case .auditList:
            guard transport.scenario == .full else { throw .denied("reading the audit trail needs the admin.audits.view permission") }
            let ask = payload as? Ws.Audit.List.Payload ?? .init()
            if scene == .stuck, ask.beforeSeq?.wrapped != nil { throw .timeout }
            let limit = Int(ask.limit ?? 100)
            let found = scene == .empty ? [] : events.lazy.filter { event in
                (ask.beforeSeq?.wrapped).map { event.seq < $0 } ?? true && (ask.sinceUs?.wrapped).map { event.occurredUs >= $0 } ?? true
                    && (ask.untilUs?.wrapped).map { event.occurredUs < $0 } ?? true && (ask.action?.wrapped).map(event.action.hasPrefix) ?? true
                    && (ask.actorID?.wrapped).map { event.actorID == $0 } ?? true && (ask.vaultID?.wrapped).map { event.vaultID == $0 } ?? true
                    && (ask.outcome?.wrapped).map { event.outcome == $0.rawValue } ?? true
            }.prefix(limit).map(\.self)
            return Ws.Audit.List.Response(events: found, nextBefore: found.count == limit ? found.last.map(\.seq) : nil)
        case .auditVerify:
            let broken = scene == .broken
            return Ws.Audit.Verify.Response(verification: .init(
                ok: !broken, eventsChecked: broken ? 12_217 : 12_431, firstSeq: 1, lastSeq: broken ? 12_217 : 12_431, brokenAt: broken ? 12_218 : nil,
                problem: broken ? "its hash does not match its content" : "", headsValid: broken ? 40 : 42, headsInvalid: broken ? 1 : 0, lastSignedSeq: 12_428,
                unsignedEvents: broken ? 0 : 3, headProblems: broken ? ["head at event 12210: does not match the chain at event 12210 (history was rewritten)"] : []))
        case .auditExport:
            return Ws.Audit.Export.Response(ndjson: "{\"type\":\"export\",\"format\":\"vh-audit-export-v1\"}\n", events: Int64(events.count))
        default: return nil
        }
    }

    private typealias Line = (action: String, message: String, outcome: String, actor: (Int64, String)?, origin: String, vault: Int64?, entry: Int64?, details: String)

    private static let lines: [Line] = [
        ("audit.view", "[audit] cooper viewed the audit trail", "success", (11, "cooper"), "device preview-device", nil, nil, "{}"),
        ("fs.move", "[fs] cooper moved entry 41270 in vault 4", "success", (11, "cooper"), "device preview-device", 4, 41_270, "{}"),
        ("auth.login.failure", "[auth] sign-in refused for 'maya': invalid password", "failure", (3, "maya"), "", nil, nil, #"{"ip":"203.0.113.24","reason":"invalid password"}"#),
        ("auth.login.success", "[auth] maya signed in", "success", (3, "maya"), "", nil, nil, #"{"aal":2,"amr":"pwd+webauthn","ip":"192.168.1.33","method":"passkey"}"#),
        ("device.scope.refused", "[device] device preview-device (scope read) was refused fs.delete (destructive)", "denied", (11, "cooper"), "device preview-device mcp scope read", nil, nil,
         #"{"command":"fs.delete","device":1,"effect":"destructive","scope":"read","surface":"mcp"}"#),
        ("rbac.vault_role.assign", "[rbac] cooper assigned vault role contributor to user 4 on vault 1", "success", (11, "cooper"), "device preview-device", 1, nil, #"{"role":"contributor","user_id":4}"#),
        ("ops.users", "[ops::users] cooper created user sam with role auditor", "info", nil, "", nil, nil, "{}"),
        ("health.finding.acknowledge", "[health] cooper acknowledged system.fuse.error_rate_elevated", "success", (11, "cooper"), "device preview-device", nil, nil,
         #"{"class":"system.fuse.error_rate_elevated","expires_at":1830000000,"note":true,"severity":"warning"}"#),
        ("fs.delete", "[fs] studio deleted entry 40112 in vault 4", "success", (14, "studio"), "connector 1c0de5ee scope write", 4, 40_112, "{}"),
        ("s3.credential.create", "[s3] cooper created S3 gateway credential 'nightly' (credential 7)", "success", (11, "cooper"), "", nil, nil, #"{"credential_id":7,"name":"nightly","secret_key":"preview-never-shown"}"#),
        ("mirror.scrub", "[mirror] vault 2: the scrub found 0 entries that differ from what was recorded", "info", nil, "", 2, nil, #"{"checked":18204,"differ":0}"#),
        ("vault.local_limit.set", "[ops::vaults] cooper changed the local limit of vault 3 ('Offsite Backup'): none -> 200 GB, so that files which have not been opened for a while leave this server's disk and stay in the bucket",
         "success", (11, "cooper"), "device preview-device", 3, nil, #"{"from":null,"limit_bytes":200000000000}"#),
        ("auth.stepup.required", "[auth::stepup] priya was refused a vault.keys operation: the recovery cooldown runs", "denied", (5, "priya"), "", nil, nil, #"{"family":"vault.keys","reason":"recovery_cooldown"}"#),
    ]

    private static let events: [WsModel.AuditEvent] = (0..<260).map { index in
        let line = lines[index % lines.count], seq = Int64(12_431 - index)
        let at = PreviewData.now - Int64(index * index * 37 + index * 420 + 90)
        func hash(_ seq: Int64) -> String { String(repeating: String(String(seq * 2_654_435_761 % 4_294_967_296 + 4_294_967_296, radix: 16).suffix(8)), count: 8) }
        return .init(seq: seq, occurredUs: at * 1_000_000, occurredAt: "", level: line.outcome == "success" || line.outcome == "info" ? "info" : "warning", action: line.action,
                     outcome: line.outcome, actorID: line.actor?.0, actor: line.actor?.1 ?? "", origin: line.origin, vaultID: line.vault, entryID: line.entry,
                     message: line.message, details: line.details, prevHash: hash(seq - 1), hash: hash(seq))
    }
}
#endif
