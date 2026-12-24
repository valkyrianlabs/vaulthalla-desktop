#if DEBUG
import Foundation
import Synchronization
import VHContract
import VHNodes
import VHTransport

/// PREVIEW DATA, DEBUG only: email settings for the preview nodes. `-VHDebugEmail none|ses|key|resend|off|nokey` sets how
/// "Home lab" sends; `-VHDebugEmailTest sent|sandbox|sender|domain` sends a test and answers it that way. Keys are
/// accepted and dropped.
nonisolated enum EmailPreviewData: PreviewFeature {
    private static let scene = UserDefaults.standard.string(forKey: "VHDebugEmail") ?? "ses"
    private static let config = Mutex(initial)

    private static var initial: Ws.Email.Config.Get.Response {
        let roles = scene == "ses" || scene == "off"
        let provider = switch scene {
        case "none": "none"
        case "resend": "resend"
        default: "ses"
        }
        return .init(
            email: .init(enabled: scene != "none" && scene != "off", provider: provider,
                         from: scene == "none" ? "Vaulthalla <ops@example.com>" : "Home Lab (preview) <vaulthalla@example.org>",
                         replyTo: nil, baseURL: scene == "none" ? nil : "https://vault.example.org",
                         resend: .init(endpoint: "https://api.resend.com/emails"),
                         ses: .init(region: "us-east-1", auth: roles ? "roles_anywhere" : "access_key",
                                    rolesAnywhere: roles ? .value(.init(
                                        trustAnchorArn: "arn:aws:rolesanywhere:us-east-1:123456789012:trust-anchor/11111111-2222-3333-4444-555555555555",
                                        profileArn: "arn:aws:rolesanywhere:us-east-1:123456789012:profile/11111111-2222-3333-4444-555555555555",
                                        roleArn: "arn:aws:iam::123456789012:role/vaulthalla-preview-email", certificateSource: "managed")) : .null)),
            operatorEmails: .init(
                enabled: true,
                recipients: scene == "none" ? .init(alerts: [], weekly: [], security: [])
                    : .init(alerts: ["me@example.org", "night-shift@example.org"], weekly: ["me@example.org"], security: ["me@example.org"]),
                alerting: .init(enabled: true, minSeverity: "warning", dedupeWindowMinutes: 60, repeatAfterHours: 24,
                                sendRecovery: true, healthPollSeconds: 60),
                weeklyDigest: .init(enabled: true, weekday: "monday", hourLocal: 8, timezone: "America/Denver"),
                securityAlerts: .init(enabled: true, adminRoleChanges: true)),
            secrets: .init(available: true, resendAPIKey: scene == "resend", sesAccessKeyID: scene == "key", sesSecretAccessKey: scene == "key"))
    }

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any?
    {
        switch command {
        case .emailConfigGet, .emailConfigUpdate, .emailHistory, .emailProviderSecretSet, .emailTestSend:
            guard transport.scenario == .full else {
                throw .denied("Permission denied: operator email administration requires super-admin.")
            }
        default: return nil
        }
        switch command {
        case .emailConfigGet: return config.withLock { $0 }
        case .emailConfigUpdate:
            guard let patch = payload as? Ws.Email.Config.Update.Payload else { throw .invalid("Bad payload.") }
            return config.withLock { now in
                if let email = patch.email {
                    if let on = email.enabled { now.email.enabled = on }
                    if let provider = email.provider { now.email.provider = provider }
                    if let from = email.from { now.email.from = from }
                    if let reply = email.replyTo { now.email.replyTo = reply.wrapped }
                    if let url = email.baseURL { now.email.baseURL = url.wrapped }
                }
                if let to = patch.operatorEmails?.recipients {
                    now.operatorEmails.recipients.alerts = to.alerts ?? now.operatorEmails.recipients.alerts
                    now.operatorEmails.recipients.weekly = to.weekly ?? now.operatorEmails.recipients.weekly
                    now.operatorEmails.recipients.security = to.security ?? now.operatorEmails.recipients.security
                }
                return Ws.Email.Config.Update.Response(
                    email: now.email, operatorEmails: now.operatorEmails,
                    secrets: .init(available: true, resendAPIKey: now.secrets.resendAPIKey,
                                   sesAccessKeyID: now.secrets.sesAccessKeyID, sesSecretAccessKey: now.secrets.sesSecretAccessKey))
            }
        case .emailProviderSecretSet:
            return Ws.Email.Provider.Secret.Set.Response(
                secrets: .init(available: true, resendAPIKey: true, sesAccessKeyID: true, sesSecretAccessKey: true))
        case .emailTestSend:
            let to = (payload as? Ws.Email.Test.Send.Payload)?.to ?? ""
            let sesStart = "provider ses failed (HTTP 400): Email address is not verified. The following identities failed the check in region US-EAST-1: "
            switch UserDefaults.standard.string(forKey: "VHDebugEmailTest") {
            case "sandbox": throw .error(sesStart + to)
            case "sender": throw .error(sesStart + "vaulthalla@example.org")
            case "domain":
                throw .error("provider resend failed (HTTP 403): The example.org domain is not verified. Please, add and verify your domain on https://resend.com/domains")
            default:
                return Ws.Email.Test.Send.Response(status: "sent", to: to, subject: "Vaulthalla test email", provider: "ses")
            }
        default:
            return Ws.Email.History.Response(history: [
                record(3, "Weekly recap (preview)", "weekly", "sent", days: 1),
                record(2, "Backup bucket unreachable (preview)", "alert", "failed", days: 3,
                       error: "provider ses failed (HTTP 400): Email address is not verified. The following identities failed the check in region US-EAST-1: night-shift@example.org"),
                record(1, "Vaulthalla test email", "test", "suppressed", days: 6, error: "email.enabled is false"),
            ])
        }
    }

    private static func record(_ id: Int64, _ subject: String, _ type: String, _ status: String, days: Double,
                               error: String? = nil) -> WsModel.EmailDeliveryRecord {
        let at = Date.now.addingTimeInterval(-days * 86_400).formatted(.iso8601)
        return .init(id: id, eventKey: "preview-\(id)", eventType: type, severity: "info", provider: "ses", subject: subject,
                     recipientGroup: type, recipientCount: 1, status: status, errorSummary: error, fingerprint: "preview",
                     firstSeenAt: at, lastSeenAt: at, sentAt: status == "sent" ? at : nil, createdAt: at)
    }
}
#endif
