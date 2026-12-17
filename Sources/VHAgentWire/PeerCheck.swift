public import Foundation
import Darwin
import Security

/// The other end of a connection, as the kernel reports it: its user and its audit token (never its pid, which can be
/// reused by another process between the question and the answer).
public struct AgentPeer: Sendable, Hashable {
    public var uid: uid_t
    /// `audit_token_t`'s bytes (`LOCAL_PEERTOKEN`).
    public var auditToken: Data

    public init(uid: uid_t, auditToken: Data) {
        self.uid = uid
        self.auditToken = auditToken
    }

    /// The peer of a connected Unix socket; nil when the kernel won't say.
    static func of(_ fd: Int32) -> AgentPeer? {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              Int(length) == MemoryLayout<audit_token_t>.size
        else { return nil }
        return AgentPeer(uid: uid, auditToken: withUnsafeBytes(of: &token) { Data($0) })
    }
}

/// Whether a peer may talk to this side. The app accepts only Vaulthalla's own bridge; the bridge sends nothing to
/// anything but Vaulthalla's own app. Tests inject their own.
public protocol PeerCheck: Sendable {
    /// nil: accepted; otherwise why not, in words (logged, never sent).
    func refusal(_ peer: AgentPeer) -> String?
}

/// The real check: the peer runs as this user, and its code (found by its audit token) is valid and signed by this
/// process's own team with the expected identifier (`identifier "…" and anchor apple generic and certificate
/// leaf[subject.OU] = "<TEAM>"`).
///
/// **A build without a team** (unsigned, ad hoc, `swift run`) has no team to require. A release build then refuses
/// every peer: AI apps get nothing from it. A DEBUG build accepts a peer of the same user only, whatever its signature,
/// so a development build works on its author's Mac; ``isEnforcing`` says which.
public struct CodeSignaturePeerCheck: PeerCheck {
    /// The bridge (`vaulthalla-mcp.app`) as signed in the app.
    public static let bridgeIdentifier = "sh.vaulthalla.app.mcp"
    /// The app.
    public static let appIdentifier = "sh.vaulthalla.app"

    public let identifier: String
    /// The team to require; nil: this process has none.
    public let team: String?
    let user: uid_t

    public init(identifier: String, team: String? = SigningTeam.current(), user: uid_t = geteuid()) {
        self.identifier = identifier
        self.team = team
        self.user = user
    }

    /// Whether the signature is checked (a team is known); false means DEBUG's same-user fallback, or refusing all.
    public var isEnforcing: Bool { team != nil }

    /// The code requirement a peer must meet; nil without a team.
    public var requirement: String? {
        guard let team, SigningTeam.isValid(team) else { return nil }
        return "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    public func refusal(_ peer: AgentPeer) -> String? {
        guard peer.uid == user else { return "another user's process" }
        guard let requirement else {
            #if DEBUG
            return nil
            #else
            return "this build of Vaulthalla isn't signed, so it can't tell its own bridge from another program"
            #endif
        }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: peer.auditToken] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return "its code couldn't be found"
        }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req else {
            return "the requirement couldn't be made"
        }
        let status = SecCodeCheckValidity(code, [], req)
        return status == errSecSuccess ? nil : "its signature isn't \(identifier)'s by this team (\(status))"
    }
}

/// The team that signed this process, from its own signature.
public enum SigningTeam {
    public static func current() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              isValid(team)
        else { return nil }
        return team
    }

    /// Ten letters or digits, nothing a requirement string could be bent by.
    public static func isValid(_ team: String) -> Bool {
        team.count == 10 && team.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }
}
