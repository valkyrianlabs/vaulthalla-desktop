public import Foundation
public import VHContract

// IAM Roles Anywhere: how an AWS credential signs in without a long-lived access key. The web console's
// features/aws/rolesAnywhere.ts and RolesAnywhereFields.tsx are the reference for the rules and the words; the daemon
// checks more (one account, one region) and gets a real session from AWS before it saves anything.

/// How a provider credential signs in (`APIKey.auth`).
public enum AwsSignIn: String, CaseIterable, Identifiable, Hashable, Sendable {
    case rolesAnywhere = "roles_anywhere"
    case accessKey = "access_key"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .rolesAnywhere: "IAM Roles Anywhere (recommended)"
        case .accessKey: "Access key"
        }
    }
}

extension WsModel.APIKey {
    /// A server without Roles Anywhere sends no `auth`: its keys are access keys.
    public var signIn: AwsSignIn { auth.flatMap(AwsSignIn.init(rawValue:)) ?? .accessKey }
}

/// The web console's words, kept identical where the Mac doesn't need its own.
public enum AwsSignInCopy {
    public static let accessKeyWarning = "An IAM user’s access key never expires and is a known way to lose an AWS "
        + "account. IAM Roles Anywhere is recommended instead."
    public static let explanation = "Vaulthalla issues a short-lived certificate for every session and trades it for "
        + "temporary AWS credentials. No secret is stored."
    public static let bucketHint = "The only bucket this credential may use. AWS enforces it."
    public static let steps = [
        "In your browser, sign in to AWS as an administrator.",
        "Tick the box about IAM resources and choose Create stack. It takes under a minute.",
        "Copy SetupCode from the Outputs tab and paste it here.",
    ]
    public static let commandsHint = "Run them in a shell signed in to AWS as an administrator, then paste the last "
        + "line here."
    public static let codeHint = "From AWS, when the setup there is complete."
    public static let codeProblem = "That isn’t a setup code. Copy SetupCode from the stack’s Outputs tab."
    public static let badLink = "The node sent a link that isn’t the AWS console, so it wasn’t opened. Run the commands "
        + "below instead."

    public static func noConsole(_ region: String) -> String {
        "AWS has no setup page for \(region). Run the commands below instead."
    }

    /// The certificate AWS trusts is issued for the credential's name.
    public static func renamed(from name: String) -> String {
        "The setup in AWS is for a credential named “\(name)”. Use that name, or set up again."
    }
}

/// The three ARNs a Roles Anywhere sign-in needs, as typed or pasted.
public struct RolesAnywhereArns: Hashable, Sendable {
    public var trustAnchor: String
    public var profile: String
    public var role: String

    public init(trustAnchor: String = "", profile: String = "", role: String = "") {
        self.trustAnchor = trustAnchor
        self.profile = profile
        self.role = role
    }

    public init(_ config: WsModel.RolesAnywhere?) {
        self.init(trustAnchor: config?.trustAnchorArn ?? "", profile: config?.profileArn ?? "", role: config?.roleArn ?? "")
    }

    /// The ARNs in `code`: the SetupCode AWS shows, or any text that names each of them once. Nil when one is missing
    /// or two differ. Mirrors the daemon's aws::withSetupCode.
    public init?(setupCode code: String) {
        guard code.utf8.count <= 8192 else { return nil }
        // A role's name may hold a comma, which also separates the ARNs: it ends where the next ARN starts.
        let arn = /arn:aws[a-z\-]*:(?:rolesanywhere:[a-z0-9\-]+:[0-9]{12}:(trust-anchor|profile)\/[A-Za-z0-9\-]+|iam::[0-9]{12}:role\/(?:(?!,arn:)[A-Za-z0-9_+=,.@\/\-])+)/
        var found: [String: String] = [:]
        for match in code.matches(of: arn) {
            let kind = match.output.1.map(String.init) ?? "role"
            let text = String(match.output.0)
            if let other = found[kind], other != text { return nil }
            found[kind] = text
        }
        guard let trustAnchor = found["trust-anchor"], let profile = found["profile"], let role = found["role"] else {
            return nil
        }
        self.init(trustAnchor: trustAnchor, profile: profile, role: role)
    }

    public var trimmed: RolesAnywhereArns {
        RolesAnywhereArns(trustAnchor: trustAnchor.trimmingCharacters(in: .whitespacesAndNewlines),
                          profile: profile.trimmingCharacters(in: .whitespacesAndNewlines),
                          role: role.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Problems (an ARN pasted into the wrong field)

    public var trustAnchorProblem: String? {
        trimmed.trustAnchor.wholeMatch(of: /arn:aws[a-z\-]*:rolesanywhere:[a-z0-9\-]+:[0-9]{12}:trust-anchor\/\S+/) == nil
            ? "Use a trust anchor ARN: arn:aws:rolesanywhere:…:trust-anchor/…" : nil
    }

    public var profileProblem: String? {
        trimmed.profile.wholeMatch(of: /arn:aws[a-z\-]*:rolesanywhere:[a-z0-9\-]+:[0-9]{12}:profile\/\S+/) == nil
            ? "Use a profile ARN: arn:aws:rolesanywhere:…:profile/…" : nil
    }

    public var roleProblem: String? {
        trimmed.role.wholeMatch(of: /arn:aws[a-z\-]*:iam::[0-9]{12}:role\/\S+/) == nil
            ? "Use a role ARN: arn:aws:iam::…:role/…" : nil
    }

    public var isValid: Bool { trustAnchorProblem == nil && profileProblem == nil && roleProblem == nil }

    /// `stored` with these ARNs: the duration and certificate files, set with the CLI, stay as they are. The subject is
    /// the server's to set and is never sent.
    public func config(updating stored: WsModel.RolesAnywhere?) -> WsModel.RolesAnywhere {
        let arns = trimmed
        var config = stored ?? WsModel.RolesAnywhere(
            trustAnchorArn: "", profileArn: "", roleArn: "",
            certificateSource: WsModel.RolesAnywhere.CertificateSource.managed)
        config.trustAnchorArn = arns.trustAnchor
        config.profileArn = arns.profile
        config.roleArn = arns.role
        config.subject = nil
        return config
    }
}

/// The link `aws.setup` answers with, opened in the browser only when it is the AWS console.
public enum AwsConsoleLink {
    public static func url(_ text: String) -> URL? {
        guard let url = URL(string: text, encodingInvalidCharacters: false), url.scheme?.lowercased() == "https",
              url.user() == nil, url.password() == nil, url.port == nil, let host = url.host()?.lowercased(),
              host.wholeMatch(of: /(?:[a-z0-9\-]+\.)+console\.aws\.amazon\.com/) != nil else { return nil }
        return url
    }
}
