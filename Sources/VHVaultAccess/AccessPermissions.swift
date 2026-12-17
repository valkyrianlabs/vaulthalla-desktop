import Foundation

/// Which of vl-rbac's vault permissions an AI app can hold on this Mac (design/lite-node.md, "Access: one owner"): only
/// those this Mac enforces when the bridge asks, the file and folder permissions, without sharing. This is the one rule,
/// in one place: the editor offers only these, and every role stored or evaluated here, the library's presets included,
/// is rebuilt from these alone before it decides anything (``stripped(_:)``), so anything else is never granted.
///
/// A permission the library's catalogue adds is neither offered nor granted until it is placed here: in ``offered`` if
/// this Mac enforces it, or under one of ``notHere``'s families with the reason. `AccessPermissionsTests` fails until it
/// is placed one way or the other.
public enum AccessPermissions {
    /// The file and folder permissions the bridge's tools follow (list, read, write, create folders, rename, move, copy,
    /// delete to the vault's trash).
    public static let offered: Set<String> = [
        "vault.fs.files.preview", "vault.fs.files.upload", "vault.fs.files.download", "vault.fs.files.overwrite",
        "vault.fs.files.rename", "vault.fs.files.delete", "vault.fs.files.move", "vault.fs.files.copy",
        "vault.fs.directories.list", "vault.fs.directories.upload", "vault.fs.directories.download",
        "vault.fs.directories.touch", "vault.fs.directories.delete", "vault.fs.directories.rename",
        "vault.fs.directories.move", "vault.fs.directories.copy",
    ]

    /// Families of the catalogue that are never offered here, and why: by qualified-name prefix.
    public static let notHere: [String: String] = [
        "vault.roles.": "An app never gives or changes access.",
        "vault.sync.": "Sync on this Mac is the owner's, not an app's.",
        "vault.fs.files.share.": "Vaults on this Mac have no shares.",
        "vault.fs.directories.share.": "Vaults on this Mac have no shares.",
    ]

    public static func isOffered(_ qualified: String) -> Bool { offered.contains(qualified) }

    /// Why a catalogue permission isn't offered: a family of ``notHere``, or not placed yet.
    public static func whyNot(_ qualified: String) -> String? {
        if isOffered(qualified) { return nil }
        return notHere.first { qualified.hasPrefix($0.key) }?.value ?? "Not placed on this Mac yet, so never granted."
    }

    /// The catalogue's permissions this Mac offers, in the library's order, with its descriptions.
    public static func catalogue() throws(RbacError) -> [RbacPermission] {
        try Rbac.catalogue().filter { isOffered($0.qualified) }
    }

    /// `role` rebuilt from the offered permissions alone: everything else not granted, and none of its overrides (path
    /// overrides on this Mac belong to a grant, not a role). What every decision here is made on.
    static func stripped(_ role: RbacRole, name: String = "", description: String = "") throws(RbacError) -> RbacRole {
        let out = try RbacRole.empty(name: name, description: description)
        for qualified in offered.sorted() {
            if try role.granted(qualified) { try out.set(qualified, true) }
        }
        return out
    }

    /// The offered permissions `role` grants.
    static func granted(by role: RbacRole) throws(RbacError) -> Set<String> {
        var out: Set<String> = []
        for qualified in offered {
            if try role.granted(qualified) { out.insert(qualified) }
        }
        return out
    }

    /// A role granting exactly `granted`'s offered permissions, in the library's role JSON: how a custom role is kept.
    static func roleJSON(granting granted: Set<String>, name: String, description: String) throws(RbacError) -> String {
        let role = try RbacRole.empty(name: name, description: description)
        for qualified in granted.intersection(offered).sorted() { try role.set(qualified, true) }
        return try role.json()
    }
}
