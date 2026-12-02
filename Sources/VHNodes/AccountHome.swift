import Foundation
public import VHContract
public import VHCore

/// Which server an account belongs to. A server that mirrors another server's vaults holds remote accounts: `users`
/// rows standing for the other server's people, kept for attribution on the mirrored vaults, which never sign in
/// there and can't own a new vault there (`remote`, `home_node`, `home_id`, `home_node_name` on every user object,
/// from the server after 1.30). Servers 1.30 and older don't send these fields: every account then reads as local.
public struct AccountHome: Hashable, Sendable {
    public var isRemote: Bool
    /// The home server's node id; nil on a local account.
    public var nodeID: String?
    /// The account's id on its home server.
    public var homeID: Int64?
    /// The home server's name as the answering server knows it (its linked server); nil when it doesn't know it.
    public var nodeName: String?

    public init(remote: Bool?, nodeID: String?, homeID: Int64?, nodeName: String?) {
        isRemote = remote == true
        self.nodeID = nodeID
        self.homeID = homeID
        self.nodeName = nodeName
    }

    public static let local = AccountHome(remote: false, nodeID: nil, homeID: nil, nodeName: nil)

    /// The home server's name for a remote account, nil for a local one: the name the answering server gives, else
    /// the display name of a node this Mac has saved with that server id, else the first 8 characters of the id.
    public func serverName(savedNodes: [Node] = []) -> String? {
        guard isRemote else { return nil }
        if let nodeName = nodeName?.trimmingCharacters(in: .whitespaces), !nodeName.isEmpty { return nodeName }
        guard let nodeID, !nodeID.isEmpty else { return "another server" }
        if let saved = savedNodes.first(where: { $0.serverNodeID?.caseInsensitiveCompare(nodeID) == .orderedSame }) {
            return saved.displayName
        }
        return String(nodeID.prefix(8))
    }
}

/// How an account's name reads in the app.
public enum AccountNames {
    /// A remote account the server knows only by number gets the placeholder name `#<id>@<home node id>` (the id
    /// shortened or whole): it reads "User <id>". Everything else reads as its name. With the home server's id known,
    /// the part after `@` must start it; without (an older server), it must look like a node id (8 or more hex digits
    /// and hyphens).
    public static func display(_ name: String, homeNode: String?) -> String {
        placeholderNumber(name, homeNode: homeNode).map { "User \($0)" } ?? name
    }

    /// The number in a placeholder name, nil for any other name.
    public static func placeholderNumber(_ name: String, homeNode: String?) -> String? {
        guard name.hasPrefix("#"), let at = name.firstIndex(of: "@") else { return nil }
        let digits = name[name.index(after: name.startIndex)..<at]
        let home = name[name.index(after: at)...]
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber), !home.isEmpty else {
            return nil
        }
        if let homeNode, !homeNode.isEmpty {
            guard homeNode.lowercased().hasPrefix(home.lowercased()) else { return nil }
        } else {
            guard home.count >= 8, home.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        }
        return String(digits)
    }
}

/// A user object of any of the server's shapes (`User`, `UserSummary`, `SessionUser`).
public protocol HomedAccount {
    var id: Int64 { get }
    var name: String { get }
    var remote: Bool? { get }
    var homeNode: String? { get }
    var homeID: Int64? { get }
    var homeNodeName: String? { get }
}

extension WsModel.User: HomedAccount {}
extension WsModel.UserSummary: HomedAccount {}
extension WsModel.SessionUser: HomedAccount {}

extension HomedAccount {
    public var home: AccountHome {
        AccountHome(remote: remote, nodeID: homeNode, homeID: homeID, nodeName: homeNodeName)
    }

    /// Another server's person (only a server that sends `remote` says so).
    public var isRemote: Bool { remote == true }

    /// The name as people read it ("User 3" for a placeholder).
    public var displayName: String { AccountNames.display(name, homeNode: homeNode) }

    /// Whether the account can hold something on the answering server (own a vault, hold a role, join a group): a
    /// local account. A placeholder name counts as remote even from a server that doesn't say so.
    public var isLocalAccount: Bool {
        !isRemote && AccountNames.placeholderNumber(name, homeNode: homeNode) == nil
    }
}
