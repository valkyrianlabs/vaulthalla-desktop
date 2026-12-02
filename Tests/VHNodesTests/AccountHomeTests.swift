import Foundation
import Testing
import VHContract
import VHCore
import VHNodes

/// Remote accounts (another server's people on a mirror node): decoding from servers with and without the home
/// fields, the server name a pill shows, and how placeholder names read.
struct AccountHomeTests {
    private static let homeNode = "c853635b-49eb-4bad-be13-3285c3108adc"

    /// `auth.users.list` as server 1.30 answers it: no `remote` or home fields.
    private static let list130 = #"""
        {"users": [
          {"id": 1, "name": "admin", "email": null, "is_protected": true, "system_only": false, "is_active": true,
           "created_at": "2026-11-01T10:00:00Z", "updated_at": "2026-11-01T10:00:00Z", "last_login": null,
           "password_changed_at": null, "deactivated_at": null, "linux_uid": 0,
           "admin_role": {"id": 9, "name": "super_admin", "description": "", "type": "admin", "assigned_at": null}, "vault_roles": []},
          {"id": 12, "name": "admin", "email": null, "is_protected": false, "system_only": false, "is_active": true,
           "created_at": "2026-11-27T10:00:00Z", "updated_at": "2026-11-27T10:00:00Z", "last_login": null,
           "password_changed_at": null, "deactivated_at": null, "admin_role": null, "vault_roles": []},
          {"id": 13, "name": "#3@c853635b-49eb-4bad-be13-3285c3108adc", "email": null, "is_protected": false,
           "system_only": false, "is_active": true, "created_at": "2026-11-27T10:00:00Z",
           "updated_at": "2026-11-27T10:00:00Z", "last_login": null, "password_changed_at": null,
           "deactivated_at": null, "admin_role": null, "vault_roles": []}
        ]}
        """#

    /// The same accounts from a server that sends the home fields.
    private static let listNew = #"""
        {"users": [
          {"id": 1, "name": "admin", "email": null, "is_protected": true, "system_only": false, "is_active": true,
           "created_at": "2026-11-01T10:00:00Z", "updated_at": "2026-11-01T10:00:00Z", "last_login": null,
           "password_changed_at": null, "deactivated_at": null, "linux_uid": 0, "remote": false, "home_node": null,
           "home_id": null, "home_node_name": null,
           "admin_role": {"id": 9, "name": "super_admin", "description": "", "type": "admin", "assigned_at": null}, "vault_roles": []},
          {"id": 12, "name": "admin", "email": null, "is_protected": false, "system_only": false, "is_active": true,
           "created_at": "2026-11-27T10:00:00Z", "updated_at": "2026-11-27T10:00:00Z", "last_login": null,
           "password_changed_at": null, "deactivated_at": null, "remote": true,
           "home_node": "c853635b-49eb-4bad-be13-3285c3108adc", "home_id": 1, "home_node_name": "vps",
           "admin_role": null, "vault_roles": []},
          {"id": 13, "name": "#3@c853635b-49eb-4bad-be13-3285c3108adc", "email": null, "is_protected": false,
           "system_only": false, "is_active": true, "created_at": "2026-11-27T10:00:00Z",
           "updated_at": "2026-11-27T10:00:00Z", "last_login": null, "password_changed_at": null,
           "deactivated_at": null, "remote": true, "home_node": "c853635b-49eb-4bad-be13-3285c3108adc",
           "home_id": 3, "home_node_name": null, "admin_role": null, "vault_roles": []}
        ]}
        """#

    private func decode(_ json: String) throws -> [WsModel.UserSummary] {
        try JSONDecoder().decode(Ws.Auth.Users.List.Response.self, from: Data(json.utf8)).users
    }

    @Test func aServerWithoutHomeFieldsDecodesEveryAccountAsLocal() throws {
        let users = try decode(Self.list130)
        #expect(users.count == 3)
        for user in users {
            #expect(user.remote == nil && user.homeNode == nil && user.homeID == nil && user.homeNodeName == nil)
            #expect(!user.isRemote)
            #expect(user.home == AccountHome.local)
            #expect(user.home.serverName() == nil)
        }
        // The placeholder still reads as a person's number, and isn't offered to hold anything here.
        #expect(users[2].displayName == "User 3")
        #expect(!users[2].isLocalAccount)
        #expect(users[0].isLocalAccount && users[1].isLocalAccount)
    }

    @Test func aServerWithHomeFieldsTellsRemoteAccountsApart() throws {
        let users = try decode(Self.listNew)
        #expect(!users[0].isRemote && users[0].isLocalAccount)
        #expect(users[1].isRemote && !users[1].isLocalAccount)
        #expect(users[1].home == AccountHome(remote: true, nodeID: Self.homeNode, homeID: 1, nodeName: "vps"))
        #expect(users[1].home.serverName() == "vps")
        #expect(users[1].displayName == "admin")
        #expect(users[2].displayName == "User 3")
        #expect(users[2].home.serverName() == "c853635b", "no name known: the id's first 8 characters")
    }

    @Test func sessionAndFullUsersDecodeWithoutHomeFields() throws {
        let user = #"""
            {"id": 1, "name": "admin", "email": null, "is_protected": true, "system_only": false, "is_active": true,
             "created_at": "x", "updated_at": "x", "last_login": null, "password_changed_at": null,
             "deactivated_at": null,
             "admin_role": {"id": 9, "name": "super_admin", "description": "", "created_at": 1, "updated_at": 1,
                            "assigned_at": null, "user_id": null, "permissions": [],
                            "s3_gateway": {"view": true, "manage_service": true, "manage_credentials": true,
                                           "assign_principal": true, "manage_buckets": true, "manage_budgets": true}},
             "vault_roles": []}
            """#
        let full = try JSONDecoder().decode(WsModel.User.self, from: Data(user.utf8))
        #expect(!full.isRemote && full.home == .local)
    }

    @Test func serverNamePrefersTheServersNameThenASavedNodeThenTheIDPrefix() {
        let saved = [
            Node(id: NodeID(rawValue: "a"), displayName: "Laptop", endpoint: NodeEndpoint(host: "a.local")),
            Node(id: NodeID(rawValue: "b"), displayName: "VPS (saved)", endpoint: NodeEndpoint(host: "b.example.com"),
                 serverNodeID: Self.homeNode.uppercased()),
        ]
        let named = AccountHome(remote: true, nodeID: Self.homeNode, homeID: 1, nodeName: "vps")
        #expect(named.serverName(savedNodes: saved) == "vps")
        let unnamed = AccountHome(remote: true, nodeID: Self.homeNode, homeID: 1, nodeName: nil)
        #expect(unnamed.serverName(savedNodes: saved) == "VPS (saved)")
        #expect(unnamed.serverName(savedNodes: Array(saved.prefix(1))) == "c853635b")
        let blank = AccountHome(remote: true, nodeID: Self.homeNode, homeID: 1, nodeName: "  ")
        #expect(blank.serverName() == "c853635b")
        #expect(AccountHome.local.serverName(savedNodes: saved) == nil)
    }

    @Test func placeholderNamesReadAsUserNumbers() {
        #expect(AccountNames.display("#3@c853635b-49eb-4bad-be13-3285c3108adc", homeNode: Self.homeNode) == "User 3")
        #expect(AccountNames.display("#42@c853635b", homeNode: Self.homeNode) == "User 42", "a shortened home id")
        #expect(AccountNames.display("#3@C853635B", homeNode: Self.homeNode) == "User 3")
        #expect(AccountNames.display("#3@c853635b-49eb", homeNode: nil) == "User 3", "an older server: id-shaped")
        // Anything else keeps its name.
        #expect(AccountNames.display("#3@deadbeef", homeNode: Self.homeNode) == "#3@deadbeef", "another server's id")
        #expect(AccountNames.display("#3@vps", homeNode: nil) == "#3@vps", "not id-shaped")
        #expect(AccountNames.display("#x@c853635b", homeNode: Self.homeNode) == "#x@c853635b")
        #expect(AccountNames.display("#@c853635b", homeNode: Self.homeNode) == "#@c853635b")
        #expect(AccountNames.display("#3@", homeNode: Self.homeNode) == "#3@")
        #expect(AccountNames.display("admin", homeNode: Self.homeNode) == "admin")
        #expect(AccountNames.display("maya@example.com", homeNode: nil) == "maya@example.com")
        #expect(AccountNames.placeholderNumber("#٣@c853635b", homeNode: Self.homeNode) == nil, "ASCII digits only")
    }
}
