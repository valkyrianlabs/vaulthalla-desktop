public import Foundation

/// Which role a grant holds: one of vl-rbac's presets ("basic roles") by the library's name, or one of the owner's
/// custom roles by its id.
public enum AccessRoleRef: Hashable, Sendable, Codable {
    case basic(String)
    case custom(UUID)

    /// Giving an app access starts here (design/lite-node.md, "Access: one owner").
    public static let `default` = AccessRoleRef.basic("reader")

    enum CodingKeys: String, CodingKey { case basic, custom }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let name = try c.decodeIfPresent(String.self, forKey: .basic) {
            self = .basic(name)
        } else {
            self = .custom(try c.decode(UUID.self, forKey: .custom))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .basic(let name): try c.encode(name, forKey: .basic)
        case .custom(let id): try c.encode(id, forKey: .custom)
        }
    }
}

/// A basic role: one of vl-rbac's presets, as this Mac offers it (only the permissions ``AccessPermissions`` offers).
public struct BasicRole: Hashable, Sendable, Identifiable {
    /// The library's preset name ("reader").
    public var name: String
    /// What the preset grants here, after stripping.
    public var granted: Set<String>
    /// The other presets that are the same as this one once stripped ("manager" stands for "power_user" and "full").
    public var sameAs: [String]

    public var id: String { name }
    public var ref: AccessRoleRef { .basic(name) }
    /// "Power User" from "power_user".
    public var label: String { AccessWords.roleLabel(name) }
}

public enum BasicRoles {
    /// The library's preset names, in its order (the header's list of `vl_rbac_role_preset`). Their permissions always
    /// come from the library; only the names are listed here, because the C API has no call that lists them.
    public static let presetNames = [
        "implicit_deny", "guest", "reader", "contributor", "editor", "manager", "power_user", "full", "role_manager",
        "sync_operator",
    ]

    /// The presets this Mac offers: those that still differ once stripped to the offered permissions, each the first in
    /// the library's order with its set, and none that grants nothing ("None" is no grant at all). A preset the library
    /// doesn't have is skipped.
    public static func offered() throws(RbacError) -> [BasicRole] {
        var out: [BasicRole] = []
        for name in presetNames {
            let preset: RbacRole
            do { preset = try RbacRole.preset(name) } catch where error.status == RbacError.notFound { continue }
            let granted = try AccessPermissions.granted(by: preset)
            if granted.isEmpty { continue }
            if let index = out.firstIndex(where: { $0.granted == granted }) {
                out[index].sameAs.append(name)
            } else {
                out.append(BasicRole(name: name, granted: granted, sameAs: []))
            }
        }
        return out
    }
}

/// One of the owner's custom roles: a name, a description and the permissions granted, kept in the library's role JSON.
/// Saved once and used for any app and vault; changing it changes every grant that uses it.
public struct CustomRole: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var name: String
    public var description: String
    /// vl-rbac's role JSON (`vl_rbac_role_to_json`), with only offered permissions granted.
    public var rbac: String
    public var created: Date
    public var updated: Date

    public var ref: AccessRoleRef { .custom(id) }
}

/// A role as the owner sees it: a basic or custom role with what it grants here.
public struct AccessRoleInfo: Hashable, Sendable, Identifiable {
    public var ref: AccessRoleRef
    public var name: String
    public var description: String
    public var granted: Set<String>
    public var isBasic: Bool

    public var id: AccessRoleRef { ref }
}

/// Words the page and the decisions share.
public enum AccessWords {
    /// `power_user` → "Power User".
    public static func roleLabel(_ name: String) -> String {
        name.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// What a set of offered permissions lets an app do, in plain words: one sentence of what it can do, one of what it
    /// can't. From the permissions themselves, never from a role's name.
    public static func summary(_ granted: Set<String>) -> (can: String, cannot: String?) {
        let abilities: [(String, [String])] = [
            ("list folders", ["vault.fs.directories.list"]),
            ("preview files", ["vault.fs.files.preview"]),
            ("read and download files", ["vault.fs.files.download", "vault.fs.directories.download"]),
            ("copy", ["vault.fs.files.copy", "vault.fs.directories.copy"]),
            ("add files", ["vault.fs.files.upload", "vault.fs.directories.upload"]),
            ("create folders", ["vault.fs.directories.touch"]),
            ("change files", ["vault.fs.files.overwrite"]),
            ("rename", ["vault.fs.files.rename", "vault.fs.directories.rename"]),
            ("move", ["vault.fs.files.move", "vault.fs.directories.move"]),
            ("delete to the vault's trash", ["vault.fs.files.delete", "vault.fs.directories.delete"]),
        ]
        let can = abilities.filter { !$0.1.filter(granted.contains).isEmpty }.map(\.0)
        let cannot = abilities.filter { $0.1.filter(granted.contains).isEmpty }.map(\.0)
        guard !can.isEmpty else { return ("Can't do anything in this vault.", nil) }
        let canText = "Can " + list(can) + "."
        return (canText, cannot.isEmpty ? nil : "Can't " + list(cannot, joiner: "or") + ".")
    }

    static func list(_ items: [String], joiner: String = "and") -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) \(joiner) \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", \(joiner) " + items.last!
        }
    }
}
