public import Foundation
public import VHContract
public import VHTransport

/// Whether a node can send email as it is set up, in the words of its page.
public enum EmailStatus: Hashable, Sendable {
    case notSetUp
    case off(EmailProvider)
    /// On, but the server holds no key to sign in to the provider with.
    case needsKey(EmailProvider)
    case on(EmailProvider)
    /// A provider a newer server added.
    case other(String, enabled: Bool)

    public init(_ settings: Ws.Email.Config.Get.Response) {
        let email = settings.email
        guard let provider = EmailProvider(rawValue: email.provider) else {
            self = email.provider == WsModel.EmailConfig.Provider.none || email.provider.isEmpty
                ? .notSetUp : .other(email.provider, enabled: email.enabled)
            return
        }
        guard email.enabled else { self = .off(provider); return }
        let secrets = settings.secrets
        let signsIn = switch provider {
        case .resend: secrets.resendAPIKey
        case .ses:
            email.ses.auth == WsModel.SesEmailConfig.Auth.rolesAnywhere
                || (secrets.sesAccessKeyID && secrets.sesSecretAccessKey)
        }
        self = signsIn ? .on(provider) : .needsKey(provider)
    }

    /// The Notifications page of the web console at `address`, the server's own `email.base_url`.
    public static func consolePage(_ address: String?) -> URL? {
        guard let url = address.flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host() != nil else { return nil }
        return url.appending(path: "notifications")
    }

    public var label: String {
        switch self {
        case .notSetUp: "Not set up"
        case .off, .other(_, enabled: false): "Off"
        case .needsKey: "Needs a key"
        case .on, .other(_, enabled: true): "On"
        }
    }
}

/// The places a person has to go to at the provider.
public enum EmailProviderLinks {
    /// Where SES lists addresses and domains, and verifies them.
    public static func identities(region: String) -> URL? { ses(region, "identities") }
    /// Where SES says whether the account is in the sandbox, and takes the request to leave it.
    public static func account(region: String) -> URL? { ses(region, "account") }

    public static let resendDomains = URL(string: "https://resend.com/domains")!
    public static let resendKeys = URL(string: "https://resend.com/api-keys")!

    private static func ses(_ region: String, _ page: String) -> URL? {
        guard region.wholeMatch(of: /[a-z]{2}(?:-[a-z]+)+-[0-9]+/) != nil,
              !region.hasPrefix("cn-"), !region.hasPrefix("us-gov-") else { return nil }
        return AwsConsoleLink.url("https://\(region).console.aws.amazon.com/ses/home?region=\(region)#/\(page)")
    }
}

/// Why a test email wasn't sent: what it means and what to do, from what the provider said. Its own words are kept beside
/// it, since only the provider knows the whole reason.
public struct EmailTestProblem: Hashable, Sendable {
    public struct Link: Hashable, Sendable {
        public var title: String
        public var url: URL
    }

    public var title: String
    /// Nil when the server's words are all there is to say.
    public var advice: String?
    public var links: [Link] = []
    /// The server's words, with the provider's reason in them.
    public var reason: String

    /// - Parameter to: the address the test went to.
    public init(_ error: WsError, settings: WsModel.EmailConfig, to: String) {
        reason = error.message
        switch error {
        case .timeout, .disconnected, .cancelled:
            title = "No answer about the test email yet"
            advice = "The server may still have sent it. Recent email below says so once it knows."
            return
        default: title = "The test email wasn't sent"
        }
        let text = reason.lowercased()
        func has(_ parts: String...) -> Bool { parts.contains { text.contains($0) } }

        if has("email.enabled is false", "email.provider is none") {
            title = "Email is switched off on this server"
            advice = "Switch it on first, then send the test again."
        } else if has("missing ses access key secret", "missing ses secret access key secret", "missing resend api key secret") {
            title = "The server has no key for \(EmailProvider(rawValue: settings.provider)?.title ?? "the provider")"
            advice = "Add it to the delivery settings, then send the test again."
        } else if settings.provider == EmailProvider.ses.rawValue {
            readSes(settings, to: to, has)
        } else if settings.provider == EmailProvider.resend.rawValue {
            readResend(settings, has)
        }
        if advice == nil, has("could not resolve host", "couldn't resolve host", "timeout was reached", "timed out",
                              "could not connect", "couldn't connect", "failed to connect") {
            title = "The server couldn't reach the provider"
            advice = "Check the server's own internet connection and firewall: it sends email over HTTPS."
        }
    }

    private mutating func readSes(_ settings: WsModel.EmailConfig, to: String, _ has: (String...) -> Bool) {
        let region = settings.ses.region
        let from = EmailAddress.split(settings.from).address
        let identities = EmailProviderLinks.identities(region: region).map { Link(title: "Verify It in Amazon SES", url: $0) }
        let account = EmailProviderLinks.account(region: region).map { Link(title: "Request Production Access", url: $0) }

        if has("email address is not verified") {
            // "…The following identities failed the check in region US-EAST-1: ops@example.com, you@example.com"
            let failed = reason.range(of: "failed the check", options: .caseInsensitive)
                .map { reason[$0.upperBound...].lowercased() } ?? ""
            let sender = failed.contains(from.lowercased())
            let recipient = failed.contains(EmailAddress.split(to).address.lowercased())
                && from.caseInsensitiveCompare(EmailAddress.split(to).address) != .orderedSame
            if recipient {
                title = "Your Amazon SES account is still in the sandbox"
                advice = "Until AWS lifts that, SES sends only to addresses you verified there. Request production access in "
                    + "\(region)" + (sender ? ", and verify \(from), which SES doesn't know yet either."
                                             : ", or verify the address you test with.")
                links = [account, identities].compactMap(\.self)
            } else {
                title = "\(from) isn't verified in Amazon SES"
                advice = "SES sends only from an address or domain you verified in \(region). Verify the address, or its whole "
                    + "domain, then send the test again."
                links = [identities].compactMap(\.self)
            }
        } else if has("no aws session") {
            title = "AWS didn't let the server sign in"
            advice = "The role, profile or trust anchor in AWS may have been changed or deleted. Setting it up in AWS again "
                + "makes new ones."
        } else if has("not authorized to perform") {
            title = "AWS doesn't let this sign-in send email"
            advice = "Its policy in AWS must allow ses:SendEmail. The setup in AWS makes a role that does."
        } else if has("security token included in the request is invalid", "signature we calculated does not match",
                      "invalidclienttokenid") {
            title = "AWS doesn't accept the access key"
            advice = "It was mistyped, switched off or deleted. IAM Roles Anywhere needs no key."
        } else if has("sending paused", "sending is paused", "sending suspended", "account is paused", "suspended") {
            title = "AWS has paused sending for your account"
            advice = "AWS wrote to the address of your AWS account about it. The SES account page shows the state."
            links = [EmailProviderLinks.account(region: region).map { Link(title: "Open Amazon SES", url: $0) }].compactMap(\.self)
        } else if has("quota exceeded", "sending rate exceeded") {
            title = "Your Amazon SES account has reached its sending limit"
            advice = "Try again later, or ask AWS for a higher limit."
            links = [EmailProviderLinks.account(region: region).map { Link(title: "Open Amazon SES", url: $0) }].compactMap(\.self)
        }
    }

    private mutating func readResend(_ settings: WsModel.EmailConfig, _ has: (String...) -> Bool) {
        let from = EmailAddress.split(settings.from).address
        let domains = Link(title: "Open Resend's Domains", url: EmailProviderLinks.resendDomains)
        let keys = Link(title: "Open Resend's API Keys", url: EmailProviderLinks.resendKeys)
        if has("only send testing emails to your own") {
            title = "Resend sends only to your own address for now"
            advice = "That lasts until you verify a domain there and send from an address in it."
            links = [domains]
        } else if has("domain is not verified") {
            title = "The domain of \(from) isn't verified in Resend"
            advice = "Add the domain there and verify it, then send the test again."
            links = [domains]
        } else if has("api key is invalid", "missing api key", "api key is not active", "api key is suspended") {
            title = "Resend doesn't accept the API key"
            advice = "It was mistyped, switched off or deleted. Make a new one there and store it here."
            links = [keys]
        } else if has("quota", "too many requests") {
            title = "Your Resend account has reached its limit"
            advice = "Try again later, or raise the limit in Resend."
        }
    }
}
