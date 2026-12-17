public import VHCore

/// Which tools this Mac offers an AI app (design/lite-node.md, "This Mac is a node to AI apps"): `vaults_accessible_list`,
/// defined exactly as a node defines it (vaulthalla-server `core/usage/src/mcp/Catalog.cpp`, `typedDefinition` of the
/// operation `vaults.accessible.list`), so the bridge lists it once for the nodes and this Mac; and the file tools
/// (vl-mcp's, through ``FileToolsContract``), each only when some grant of the app allows it somewhere.
public enum ThisMacCatalog {
    public static let vaultsListName = "vaults_accessible_list"

    /// What each file tool needs at least one of (the operations' `requires_any`).
    public static let requires: [String: Set<String>] = [
        "fs_list": ["vault.fs.directories.list"],
        "fs_read": ["vault.fs.files.download"],
        "fs_write": ["vault.fs.files.upload", "vault.fs.files.overwrite"],
        "fs_mkdir": ["vault.fs.directories.touch"],
        "fs_rename": ["vault.fs.files.rename", "vault.fs.directories.rename", "vault.fs.files.move",
                      "vault.fs.directories.move"],
        "fs_delete": ["vault.fs.files.delete", "vault.fs.directories.delete"],
        "fs_copy": ["vault.fs.files.copy", "vault.fs.directories.copy"],
    ]

    /// The tools to offer: nothing without an enabled grant; `vaults_accessible_list` with any; a file tool when
    /// `permissions` (every permission the app's enabled grants give anywhere, roles and allowing folder rules together)
    /// meets its requirement.
    public static func offeredNames(_ permissions: Set<String>, anyGrant: Bool) -> Set<String> {
        guard anyGrant else { return [] }
        var names = Set([vaultsListName] + requires.filter { !$0.value.isDisjoint(with: permissions) }.map(\.key))
        // A copy also creates: an app that may create nothing anywhere isn't offered it.
        if permissions.isDisjoint(with: ["vault.fs.files.upload", "vault.fs.directories.touch"]) { names.remove("fs_copy") }
        return names
    }

    /// Their definitions: `vaults_accessible_list` first, then the file tools in the library's order.
    public static func definitions(_ offered: Set<String>, files: any FileToolsContract) -> [JSONValue] {
        guard offered.contains(vaultsListName) else { return [] }
        return [vaultsList] + files.tools(offered: offered)
    }

    /// Exactly a node's definition (pinned by `ThisMacCatalogTests` against the server's catalog).
    public static let vaultsList: JSONValue = [
        "name": "vaults_accessible_list",
        "title": "Every vault the actor reaches (owner, vault role, group role, admin policy, super admin) with browse and manage as the resolvers decide them.",
        "description": "Every vault the actor reaches (owner, vault role, group role, admin policy, super admin) with browse and manage as the resolvers decide them.\nRuns: vh vault list [--local] [--s3] [--json] [--accessible] [--limit <limit>] [--page <page>] [--sort <field>] [--direction <asc|desc>] [--filter <text>]\nEffect: read.",
        "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
        "annotations": [
            "title": "vh vault list", "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true,
            "openWorldHint": false,
        ],
    ]
}
