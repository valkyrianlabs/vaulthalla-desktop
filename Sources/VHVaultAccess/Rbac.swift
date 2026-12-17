import Foundation
import VLRbac

/// vl-rbac's C API (`vl_rbac.h`) in Swift: the server's vault permission rules, linked as a library (design/lite-node.md,
/// rule 4). Every rule is the library's (roles, presets, the permission catalogue, globs, path overrides, the filesystem
/// decision); this file only marshals. Nothing here decides anything on its own.
public enum Rbac {
    /// The linked library's version ("0.1.0").
    public static var version: String { String(cString: vl_rbac_version()) }

    /// The C ABI the linked library was built with; this module was written against ``expectedABI``.
    public static var abi: UInt32 { vl_rbac_abi_version() }
    public static let expectedABI = UInt32(VL_RBAC_ABI_VERSION)

    /// The vault permission catalogue, in the server's order (`vl_rbac_catalogue_json`, vault kind).
    public static func catalogue() throws(RbacError) -> [RbacPermission] {
        let json = try jsonOutput { out, len in vl_rbac_catalogue_json(vl_rbac_role_kind(VL_RBAC_ROLE_KIND_VAULT), out, len) }
        do {
            return try JSONDecoder().decode([RbacPermission].self, from: Data(json.utf8))
        } catch {
            throw RbacError(status: Int32(VL_RBAC_ERR_BAD_JSON), message: "the library's catalogue didn't read: \(error)")
        }
    }

    /// Whether `glob` is a valid path override pattern; nil when it is, else the library's reason in words.
    public static func globProblem(_ glob: String) -> String? {
        var err: UnsafeMutablePointer<CChar>?
        let status = glob.withText { p, n in vl_rbac_glob_validate(p, n, &err) }
        let message = take(err)
        guard status != Int32(VL_RBAC_OK) else { return nil }
        return message ?? RbacError(status: status).description
    }

    /// Whether `glob` matches the vault-absolute `path` (the library's matcher).
    public static func glob(_ glob: String, matches path: String) throws(RbacError) -> Bool {
        var out = false
        let status = glob.composed.withText { g, gn in path.composed.withText { p, pn in vl_rbac_glob_matches(g, gn, p, pn, &out) } }
        try check(status)
        return out
    }
}

/// One permission of the vault catalogue (`vl_rbac_catalogue_json`).
public struct RbacPermission: Sendable, Hashable, Decodable, Identifiable {
    /// "vault.fs.files.download".
    public var qualified: String
    /// The qualified name without its last part ("vault.fs.files").
    public var module: String
    public var slug: String
    /// The library's description, as the server shows it.
    public var description: String
    public var bitPosition: Int64
    /// Whether a path override can scope it (file and folder permissions).
    public var overridable: Bool

    public var id: String { qualified }

    enum CodingKeys: String, CodingKey {
        case qualified, module, slug, description, overridable
        case bitPosition = "bit_position"
    }
}

/// A vl-rbac status other than OK, with the library's message when it gave one.
public struct RbacError: Error, Hashable, Sendable, CustomStringConvertible {
    public let status: Int32
    public var message: String?

    public init(status: Int32, message: String? = nil) {
        self.status = status
        self.message = message
    }

    /// The library's stable name ("invalid_glob").
    public var name: String { String(cString: vl_rbac_status_name(status)) }
    public var description: String { message.map { "vl-rbac: \(name): \($0)" } ?? "vl-rbac: \(name)" }

    public static let notFound = Int32(VL_RBAC_ERR_NOT_FOUND)
    public static let invalidGlob = Int32(VL_RBAC_ERR_INVALID_GLOB)
    public static let unknownPermission = Int32(VL_RBAC_ERR_UNKNOWN_PERMISSION)
    public static let notOverridable = Int32(VL_RBAC_ERR_NOT_OVERRIDABLE)
}

/// What an AI app may ask to do in a vault: vl-rbac's filesystem actions, by the server's names.
public enum VaultAction: String, CaseIterable, Sendable, Hashable, Codable {
    case preview, list, upload, download, touch, overwrite, rename, delete, move, copy
    case shareInternal = "share_internal", sharePublic = "share_public", sharePublicValidated = "share_public_validated"
    case lookup, link

    /// The library's value for the action, looked up by name.
    var raw: vl_rbac_fs_action? {
        var out = vl_rbac_fs_action(0)
        let status = rawValue.withText { p, n in vl_rbac_fs_action_from_string(p, n, &out) }
        return status == Int32(VL_RBAC_OK) ? out : nil
    }

    /// The kind a target that doesn't exist yet is judged as: a folder for touch and link, else a file (the library's).
    public var missingTargetIsFolder: Bool {
        guard let raw else { return false }
        return vl_rbac_infer_is_directory(raw)
    }

    /// What the action does, after "may": "read files".
    public var phrase: String {
        switch self {
        case .preview: "preview files"
        case .list: "list this folder"
        case .upload: "add files"
        case .download: "read files"
        case .touch: "create folders"
        case .overwrite: "change files"
        case .rename: "rename"
        case .delete: "delete"
        case .move: "move"
        case .copy: "copy"
        case .shareInternal, .sharePublic, .sharePublicValidated: "share"
        case .lookup: "see"
        case .link: "link"
        }
    }
}

/// A vault role held by the library (`vl_rbac_role`): a value, read from any thread, changed only by its holder.
final class RbacRole: @unchecked Sendable {
    let handle: OpaquePointer

    private init(_ handle: OpaquePointer) { self.handle = handle }
    deinit { vl_rbac_role_free(handle) }

    /// One of the server's built-in vault roles by name ("reader").
    static func preset(_ name: String) throws(RbacError) -> RbacRole {
        var out: OpaquePointer?
        try check(name.withText { p, n in vl_rbac_role_preset(p, n, &out) })
        guard let out else { throw RbacError(status: Int32(VL_RBAC_ERR_INTERNAL)) }
        return RbacRole(out)
    }

    /// Nothing granted, no overrides.
    static func empty(name: String, description: String) throws(RbacError) -> RbacRole {
        var out: OpaquePointer?
        try check(name.withText { n, nn in description.withText { d, dn in vl_rbac_role_new(n, nn, d, dn, &out) } })
        guard let out else { throw RbacError(status: Int32(VL_RBAC_ERR_INTERNAL)) }
        return RbacRole(out)
    }

    /// From the library's role JSON (what ``json()`` writes).
    static func from(json: String) throws(RbacError) -> RbacRole {
        var out: OpaquePointer?
        var err: UnsafeMutablePointer<CChar>?
        let status = json.withText { p, n in vl_rbac_role_from_json(p, n, &out, &err) }
        let message = take(err)
        guard status == Int32(VL_RBAC_OK), let out else { throw RbacError(status: status, message: message) }
        return RbacRole(out)
    }

    func json() throws(RbacError) -> String {
        try jsonOutput { out, len in vl_rbac_role_to_json(handle, out, len) }
    }

    func granted(_ qualified: String) throws(RbacError) -> Bool {
        var out = false
        try check(qualified.withText { p, n in vl_rbac_role_get_permission(handle, p, n, &out) })
        return out
    }

    func set(_ qualified: String, _ value: Bool) throws(RbacError) {
        var err: UnsafeMutablePointer<CChar>?
        let status = qualified.withText { p, n in vl_rbac_role_set_permission(handle, p, n, value, &err) }
        let message = take(err)
        guard status == Int32(VL_RBAC_OK) else { throw RbacError(status: status, message: message) }
    }

    func setOverride(_ qualified: String, glob: String, allow: Bool, enabled: Bool) throws(RbacError) {
        var err: UnsafeMutablePointer<CChar>?
        let effect = vl_rbac_override_effect(allow ? VL_RBAC_OVERRIDE_ALLOW : VL_RBAC_OVERRIDE_DENY)
        let status = qualified.withText { p, n in
            glob.composed.withText { g, gn in vl_rbac_role_set_override(handle, p, n, g, gn, effect, enabled, &err) }
        }
        let message = take(err)
        guard status == Int32(VL_RBAC_OK) else { throw RbacError(status: status, message: message) }
    }

    /// `vl_rbac_decide` with only `own` set: no groups and no global policy exist on this Mac.
    func decide(_ action: VaultAction, path: String, exists: Bool, isDirectory: Bool) throws(RbacError) -> RbacDecision {
        guard let raw = action.raw else { throw RbacError(status: Int32(VL_RBAC_ERR_NOT_FOUND), message: action.rawValue) }
        var roles = vl_rbac_vault_roles(own: handle, groups: nil, n_groups: 0, global: nil)
        var out = vl_rbac_decision()
        try check(path.composed.withText { p, n in vl_rbac_decide(&roles, raw, p, n, exists, isDirectory, &out) })
        var matched: String?
        if out.override_effect != vl_rbac_override_effect(VL_RBAC_OVERRIDE_NONE) {
            matched = withUnsafeBytes(of: &out.matched_override) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        return RbacDecision(allowed: out.allowed, reason: out.reason,
                            reasonName: String(cString: vl_rbac_reason_string(out.reason)), matchedOverride: matched)
    }
}

/// The library's decision.
struct RbacDecision: Sendable, Hashable {
    var allowed: Bool
    var reason: UInt8
    /// As the server logs it ("DeniedByOverride").
    var reasonName: String
    /// The glob of the override that decided, if one did.
    var matchedOverride: String?

    var byOverride: Bool { matchedOverride != nil }
    var missingTarget: Bool {
        [VL_RBAC_REASON_MISSING_ENTRY, VL_RBAC_REASON_MISSING_PATH, VL_RBAC_REASON_MISSING_PATH_AND_ENTRY]
            .map { UInt8($0) }.contains(reason)
    }
    var wrongKind: Bool { reason == UInt8(VL_RBAC_REASON_INVALID_ACTION_FOR_ENTRY_TYPE) }
}

// MARK: - plumbing

@inline(__always)
func check(_ status: vl_rbac_status) throws(RbacError) {
    guard status == Int32(VL_RBAC_OK) else { throw RbacError(status: status) }
}

/// A message from a `char** err` parameter, released.
func take(_ message: UnsafeMutablePointer<CChar>?) -> String? {
    guard let message else { return nil }
    defer { vl_rbac_free(message) }
    return String(cString: message)
}

/// A JSON output: asks the length first, then fills.
func jsonOutput(_ fill: (UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>) -> vl_rbac_status) throws(RbacError) -> String {
    var length = 0
    let first = fill(nil, &length)
    guard first == Int32(VL_RBAC_OK) || first == Int32(VL_RBAC_ERR_BUFFER_TOO_SMALL) else { throw RbacError(status: first) }
    var buffer = [CChar](repeating: 0, count: max(length, 1))
    var capacity = buffer.count
    let status = buffer.withUnsafeMutableBufferPointer { fill($0.baseAddress, &capacity) }
    try check(status)
    return String(decoding: buffer[0 ..< capacity].map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

extension String {
    /// Unicode's composed form (NFC). The library matches bytes, and one name can be stored composed ("é") or decomposed
    /// ("e" and an accent) on a Mac, so every path and rule goes to it in one form: a deny rule typed one way would
    /// otherwise not apply to a folder named the other way.
    var composed: String { precomposedStringWithCanonicalMapping }

    /// The UTF-8 bytes as pointer and length, no terminating NUL read.
    func withText<R>(_ body: (UnsafePointer<CChar>?, Int) -> R) -> R {
        var copy = self
        return copy.withUTF8 { utf8 in
            utf8.withMemoryRebound(to: CChar.self) { body($0.baseAddress, $0.count) }
        }
    }
}
