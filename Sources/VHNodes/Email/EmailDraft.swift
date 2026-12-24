public import Foundation
public import VHContract

// How a node sends email (`email.config.*`): the draft the delivery sheet edits and the requests it becomes. The web
// console's features/notifications is the reference for the rules; the server checks everything again.

/// Who carries the email.
public enum EmailProvider: String, CaseIterable, Identifiable, Hashable, Sendable {
    case ses
    case resend

    public var id: Self { self }

    public var title: String {
        switch self {
        case .ses: "Amazon SES"
        case .resend: "Resend"
        }
    }
}

/// An address the server takes (`email::isValidEmailAddress`), and "Name <address>".
public enum EmailAddress {
    public static func isValid(_ text: String) -> Bool {
        text.utf8.count <= 254 && text.wholeMatch(of: /[^\s@<>"]+@[^\s@<>"]+\.[^\s@<>"]+/) != nil
    }

    public static func split(_ text: String) -> (name: String, address: String) {
        guard let match = text.wholeMatch(of: /\s*(.*?)\s*<([^<>]+)>\s*/) else {
            return ("", text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (String(match.1).trimmingCharacters(in: CharacterSet(charactersIn: "\"")),
                String(match.2).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func join(name: String, address: String) -> String {
        name.isEmpty ? address : "\(name) <\(address)>"
    }

    static func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The provider's key as typed. The sheet hands it over with the change and forgets it; the server never sends one back.
public struct EmailKey: Hashable, Sendable {
    public var resend = ""
    public var accessKeyID = ""
    public var secretAccessKey = ""

    public init() {}
}

/// One save: the settings and the provider's key, each only when there is something to send.
public struct EmailChange: Hashable, Sendable {
    public var settings: Ws.Email.Config.Update.Payload?
    public var key: Ws.Email.Provider.Secret.Set.Payload?

    public init(settings: Ws.Email.Config.Update.Payload? = nil, key: Ws.Email.Provider.Secret.Set.Payload? = nil) {
        self.settings = settings
        self.key = key
    }

    public var isEmpty: Bool { settings == nil && key == nil }
}

public struct EmailDraft: Hashable, Sendable {
    public let original: Ws.Email.Config.Get.Response

    public var enabled: Bool
    public var provider: EmailProvider
    public var name: String
    public var address: String
    public var replyTo: String
    public var consoleURL: String
    /// SES: where AWS sends from.
    public var region: String
    /// Roles Anywhere, unless SES already signs in with a stored access key.
    public var signIn: AwsSignIn
    public var arns: RolesAnywhereArns
    /// Who gets every kind of notice, asked with the first setup only.
    public var firstRecipient = ""
    /// The node has `aws.setup`, and with it Roles Anywhere for SES.
    public var rolesAnywhereAvailable: Bool

    public init(_ original: Ws.Email.Config.Get.Response, rolesAnywhereAvailable: Bool) {
        self.original = original
        let email = original.email
        let stored = EmailProvider(rawValue: email.provider)
        provider = stored ?? .ses
        // Setting it up means wanting it on.
        enabled = stored == nil ? true : email.enabled
        let from = EmailAddress.split(email.from)
        name = from.name
        // A new server says "ops@example.com", which nobody can send from.
        address = from.address.lowercased().hasSuffix("@example.com") ? "" : from.address
        replyTo = email.replyTo ?? ""
        consoleURL = email.baseURL ?? ""
        region = email.ses.region
        let hasRole = email.ses.auth == AwsSignIn.rolesAnywhere.rawValue
        signIn = !hasRole && original.secrets.sesAccessKeyID ? .accessKey : .rolesAnywhere
        arns = RolesAnywhereArns(email.ses.rolesAnywhere?.wrapped)
        self.rolesAnywhereAvailable = rolesAnywhereAvailable || hasRole
    }

    // MARK: State

    public var isFirstSetup: Bool { EmailProvider(rawValue: original.email.provider) == nil }

    public var offersSignIn: Bool { provider == .ses && rolesAnywhereAvailable }
    public var usesRolesAnywhere: Bool { offersSignIn && signIn == .rolesAnywhere }

    private var hadRole: Bool { original.email.ses.auth == AwsSignIn.rolesAnywhere.rawValue }

    /// The server holds a key for what is chosen. It deletes an SES access key once Roles Anywhere replaced it.
    public var hasStoredKey: Bool {
        switch provider {
        case .resend: original.secrets.resendAPIKey
        case .ses: !hadRole && original.secrets.sesAccessKeyID && original.secrets.sesSecretAccessKey
        }
    }

    /// Nobody gets anything yet: the setup asks for the first address.
    public var asksFirstRecipient: Bool {
        let to = original.operatorEmails.recipients
        return to.alerts.isEmpty && to.weekly.isEmpty && to.security.isEmpty
    }

    // MARK: Problems, in words

    public var nameProblem: String? {
        let text = EmailAddress.trim(name)
        if text.contains(/[<>"(),:;@\[\]\\\r\n]/) { return "Leave out punctuation such as quotes, commas and brackets." }
        return provider == .ses && !text.utf8.allSatisfy({ $0 < 128 })
            ? "Amazon SES takes only unaccented letters in the name." : nil
    }

    public var addressProblem: String? { Self.problem(address, required: true) }
    public var replyToProblem: String? { Self.problem(replyTo, required: false) }
    public var firstRecipientProblem: String? { Self.problem(firstRecipient, required: false) }

    public var consoleURLProblem: String? {
        let text = EmailAddress.trim(consoleURL)
        return text.isEmpty || text.wholeMatch(of: /(?i)https?:\/\/[^\s\/]\S*/) != nil
            ? nil : "Use a full address, such as https://vault.example.com."
    }

    public var regionProblem: String? {
        EmailAddress.trim(region).wholeMatch(of: /[a-z]{2}(?:-[a-z]+)+-[0-9]+/) == nil
            ? "Use an AWS region, such as us-east-1." : nil
    }

    private static func problem(_ text: String, required: Bool) -> String? {
        let text = EmailAddress.trim(text)
        return (text.isEmpty && !required) || EmailAddress.isValid(text) ? nil : "Use a full address, such as ops@example.com."
    }

    private func hasKey(_ key: EmailKey) -> Bool {
        switch provider {
        case .resend: hasStoredKey || !EmailAddress.trim(key.resend).isEmpty
        case .ses:
            usesRolesAnywhere || hasStoredKey
                || (!EmailAddress.trim(key.accessKeyID).isEmpty && !EmailAddress.trim(key.secretAccessKey).isEmpty)
        }
    }

    public func isValid(_ key: EmailKey) -> Bool {
        guard nameProblem == nil, addressProblem == nil, replyToProblem == nil, consoleURLProblem == nil,
              !asksFirstRecipient || firstRecipientProblem == nil else { return false }
        if provider == .ses, regionProblem != nil || (usesRolesAnywhere && !arns.isValid) { return false }
        return hasKey(key)
    }

    // MARK: Requests

    /// What `aws.setup` still needs, in words.
    public var setupMissing: String? { regionProblem == nil ? nil : "Name the region first." }

    public var setup: Ws.Aws.Setup.Payload {
        var payload = Ws.Aws.Setup.Payload()
        payload.email = true
        payload.region = .value(EmailAddress.trim(region))
        return payload
    }

    /// Only what differs from what the server has.
    public func change(_ key: EmailKey) -> EmailChange {
        let email = original.email
        var patch = WsModel.EmailConfig.Patch()
        if provider.rawValue != email.provider { patch.provider = provider.rawValue }
        if enabled != email.enabled { patch.enabled = enabled }
        let from = EmailAddress.join(name: EmailAddress.trim(name), address: EmailAddress.trim(address))
        if from != email.from { patch.from = from }
        let reply = EmailAddress.trim(replyTo), console = EmailAddress.trim(consoleURL)
        if reply != email.replyTo ?? "" { patch.replyTo = reply.isEmpty ? .null : .value(reply) }
        if console != email.baseURL ?? "" { patch.baseURL = console.isEmpty ? .null : .value(console) }
        if provider == .ses { patch.ses = sesPatch }

        var notices: WsModel.OperatorEmailsConfig.Patch?
        let first = EmailAddress.trim(firstRecipient)
        if asksFirstRecipient, !first.isEmpty {
            notices = .init(enabled: original.operatorEmails.enabled ? nil : true,
                            recipients: .init(alerts: [first], weekly: [first], security: [first]))
        }
        let section = patch == .init() ? nil : patch
        return EmailChange(settings: section == nil && notices == nil ? nil : .init(email: section, operatorEmails: notices),
                           key: keyPayload(key))
    }

    private var sesPatch: WsModel.SesEmailConfig.Patch? {
        let ses = original.email.ses
        var patch = WsModel.SesEmailConfig.Patch()
        let region = EmailAddress.trim(region)
        if region != ses.region { patch.region = region }
        let stored = ses.rolesAnywhere?.wrapped
        if usesRolesAnywhere {
            if !hadRole || arns.trimmed != RolesAnywhereArns(stored) {
                let config = arns.config(updating: stored)
                patch.auth = AwsSignIn.rolesAnywhere.rawValue
                patch.rolesAnywhere = .value(.init(trustAnchorArn: config.trustAnchorArn, profileArn: config.profileArn,
                                                   roleArn: config.roleArn,
                                                   certificateSource: stored == nil ? config.certificateSource : nil))
            }
        } else if hadRole {
            patch.auth = AwsSignIn.accessKey.rawValue
            patch.rolesAnywhere = .null
        }
        return patch == .init() ? nil : patch
    }

    private func keyPayload(_ key: EmailKey) -> Ws.Email.Provider.Secret.Set.Payload? {
        switch provider {
        case .resend:
            let text = EmailAddress.trim(key.resend)
            return text.isEmpty ? nil : .init(provider: .resend, apiKey: text)
        case .ses:
            let id = EmailAddress.trim(key.accessKeyID), secret = EmailAddress.trim(key.secretAccessKey)
            guard !usesRolesAnywhere, !(id.isEmpty && secret.isEmpty) else { return nil }
            return .init(provider: .ses, accessKeyID: id.isEmpty ? nil : id, secretAccessKey: secret.isEmpty ? nil : secret)
        }
    }
}
