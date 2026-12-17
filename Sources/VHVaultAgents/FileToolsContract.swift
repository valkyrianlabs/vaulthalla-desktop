public import Foundation
public import VHCore
import VLMcp

// The file tools' contract, vl-mcp's (`VLMcp`, the C API of the library vaulthalla-server shares): their definitions,
// how a call's arguments become a request, and how an outcome becomes the MCP result. The app runs all three for every
// call (``ThisMacTools``): the bridge carries the call as it came and validates nothing, so nothing here trusts it.
// Everything else (which vault, who may do what, the engine) is the app's.

/// The seam over vl-mcp: ``VLMcpFileTools`` is the one implementation.
public protocol FileToolsContract: Sendable {
    /// The definitions (MCP `Tool` objects) of the tools named in `offered`, in the library's order.
    func tools(offered: Set<String>) -> [JSONValue]
    /// A request to execute, or the finished result (an unknown or unoffered tool, bad arguments, a path with `.`,
    /// `..` or `//`, too much data, fs_delete without the human's confirmation).
    func prepare(_ name: String, _ arguments: JSONValue, offered: Set<String>) -> FilePrepared
    /// The MCP result of a prepared call's outcome.
    func finish(_ call: PreparedFileCall, _ outcome: FileToolOutcome) -> JSONValue
}

public enum FilePrepared: Sendable {
    case request(PreparedFileCall)
    case finished(JSONValue)
}

/// A request as the library validated it (absolute, normalized paths), with the call it came from, which
/// ``FileToolsContract/finish(_:_:)`` needs.
public final class PreparedFileCall: @unchecked Sendable {
    let call: OpaquePointer
    public let request: FileToolRequest

    init(call: OpaquePointer, request: FileToolRequest) {
        self.call = call
        self.request = request
    }

    deinit { vl_mcp_call_free(call) }
}

public enum FileToolRequest: Sendable, Hashable {
    case list(vault: String, path: String, limit: Int, cursor: String, search: String)
    case read(vault: String, path: String, offset: UInt64, length: UInt64)
    case write(vault: String, path: String, data: Data, replaceVersion: String?)
    case mkdir(vault: String, path: String)
    case copy(vault: String, path: String, to: String)
    case rename(vault: String, path: String, to: String)
    case delete(vault: String, path: String, recursive: Bool)

    /// The vault as the app named it: a name or a vault_uid, or an integer id's decimal digits.
    public var vault: String {
        switch self {
        case .list(let v, _, _, _, _), .read(let v, _, _, _), .write(let v, _, _, _), .mkdir(let v, _), .copy(let v, _, _),
             .rename(let v, _, _), .delete(let v, _, _): v
        }
    }
}

/// One entry as the tools show it.
public struct FileEntry: Sendable, Hashable {
    public enum Kind: Sendable { case file, folder, link }
    public var name: String
    public var path: String
    public var kind: Kind
    public var size: UInt64?
    /// Unix seconds, UTC.
    public var modified: Int64?
    /// A file's content version (what fs_write's replace_version takes); empty for anything else.
    public var version: String

    public init(name: String, path: String, kind: Kind, size: UInt64?, modified: Int64?, version: String) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modified = modified
        self.version = version
    }
}

/// Which of the request's own paths a refusal is about.
public enum FileAt: Sendable, Hashable {
    case path, pathFolder, to, toFolder
}

public enum FileRefusal: String, Sendable, Hashable, CaseIterable {
    /// Missing, or hidden from the caller: the same either way.
    case notFound = "not_found"
    case denied, exists, changed
    case notEmpty = "not_empty"
    case readOnly = "read_only"
    case busy, unsupported
    case tooLarge = "too_large"
    case isFolder = "is_folder"
    case notFolder = "not_folder"
    case noSpace = "no_space"
    case intoItself = "into_itself"
    case unavailable
    /// No such vault, or one the caller has no grant on: the same either way.
    case vaultNotFound = "vault_not_found"
    case vaultAmbiguous = "vault_ambiguous"
    case isLink = "is_link"
    case badCursor = "bad_cursor"
    /// Something may have changed: the host logs why, the app is told only that it failed.
    case failed
}

public enum FileToolOutcome: Sendable, Hashable {
    /// fs_list: what the path is, this page's entries and the next page's cursor (nil on the last).
    case listing(FileEntry.Kind, [FileEntry], next: String?)
    /// fs_read: the bytes of the range read, the file's whole size and its version.
    case bytes(Data, size: UInt64, version: String)
    /// Done; the entry made or changed when there is one; `trashed`: fs_delete's entry can be restored from the trash.
    case done(FileEntry?, trashed: Bool)
    case refused(FileRefusal, FileAt)
}

/// vl-mcp through its C API.
public struct VLMcpFileTools: FileToolsContract {
    /// The library's tools, by name.
    public static let names = ["fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_copy", "fs_rename", "fs_delete"]

    public init() {}

    /// Runs `body` with options offering exactly the library tools in `offered` (at least one), every effect allowed
    /// (the grants decide), the library's default limits (reads and writes of at most 256 KiB a call).
    static func withOptions<R>(_ offered: Set<String>, _ body: (UnsafePointer<vl_mcp_options>) -> R) -> R {
        var tools: [vl_mcp_tool] = []
        for name in names where offered.contains(name) {
            var tool = vl_mcp_tool(0)
            if name.withText({ vl_mcp_tool_from_name($0, $1, &tool) }) == VL_MCP_OK { tools.append(tool) }
        }
        var limits = vl_mcp_limits()
        vl_mcp_limits_default(&limits)
        return tools.withUnsafeBufferPointer { buffer in
            withUnsafePointer(to: &limits) { l in
                var options = vl_mcp_options(ceiling: vl_mcp_effect(VL_MCP_EFFECT_DESTRUCTIVE), offered: buffer.baseAddress,
                                             n_offered: buffer.count, limits: l)
                return body(&options)
            }
        }
    }

    /// Whether `offered` names any library tool (the library reads an empty list as every tool, so none is never asked).
    private func any(_ offered: Set<String>) -> Bool { !offered.isDisjoint(with: Self.names) }

    public func tools(offered: Set<String>) -> [JSONValue] {
        guard any(offered) else { return [] }
        var json: UnsafeMutablePointer<CChar>?
        var length = 0
        let status = Self.withOptions(offered) { vl_mcp_tools($0, &json, &length, nil) }
        defer { vl_mcp_free(json) }
        guard status == VL_MCP_OK, let json else { return [] }
        return (try? JSONDecoder().decode([JSONValue].self, from: Data(bytes: json, count: length))) ?? []
    }

    public func prepare(_ name: String, _ arguments: JSONValue, offered: Set<String>) -> FilePrepared {
        guard any(offered), offered.contains(name) else { return .finished(Self.error("unknown tool \(name)")) }
        guard let args = try? JSONEncoder().encode(arguments) else {
            return .finished(Self.error("arguments must be an object"))
        }
        var call: OpaquePointer?
        let status = Self.withOptions(offered) { options in
            name.withText { n, nl in
                args.withUnsafeBytes { a in
                    vl_mcp_prepare(n, nl, a.baseAddress?.assumingMemoryBound(to: CChar.self), a.count, options, &call, nil)
                }
            }
        }
        guard status == VL_MCP_OK, let call else {
            vl_mcp_call_free(call)
            return .finished(Self.error("arguments must be an object"))
        }
        guard vl_mcp_call_is_request(call) else {
            var json: UnsafeMutablePointer<CChar>?
            var length = 0
            defer {
                vl_mcp_free(json)
                vl_mcp_call_free(call)
            }
            guard vl_mcp_call_result(call, &json, &length) == VL_MCP_OK, let json,
                  let result = try? JSONDecoder().decode(JSONValue.self, from: Data(bytes: json, count: length))
            else { return .finished(Self.error("The call couldn't be answered.")) }
            return .finished(result)
        }
        var r = vl_mcp_request()
        guard vl_mcp_call_request(call, &r) == VL_MCP_OK, let request = Self.request(r) else {
            vl_mcp_call_free(call)
            return .finished(Self.error("The call couldn't be read."))
        }
        return .request(PreparedFileCall(call: call, request: request))
    }

    static func request(_ r: vl_mcp_request) -> FileToolRequest? {
        let vault = r.vault.string, path = r.path.string, to = r.to.string
        switch Int(r.tool) {
        case VL_MCP_TOOL_LIST:
            return .list(vault: vault, path: path, limit: Int(r.limit), cursor: r.cursor.string, search: r.search.string)
        case VL_MCP_TOOL_READ: return .read(vault: vault, path: path, offset: r.offset, length: r.length)
        case VL_MCP_TOOL_WRITE:
            return .write(vault: vault, path: path, data: r.data.bytes,
                          replaceVersion: r.has_replace_version ? r.replace_version.string : nil)
        case VL_MCP_TOOL_MKDIR: return .mkdir(vault: vault, path: path)
        case VL_MCP_TOOL_COPY: return .copy(vault: vault, path: path, to: to)
        case VL_MCP_TOOL_RENAME: return .rename(vault: vault, path: path, to: to)
        case VL_MCP_TOOL_DELETE: return .delete(vault: vault, path: path, recursive: r.recursive)
        default: return nil
        }
    }

    public func finish(_ prepared: PreparedFileCall, _ outcome: FileToolOutcome) -> JSONValue {
        let arena = Arena()
        var o = vl_mcp_outcome()
        var entries: [vl_mcp_entry] = []
        var single = vl_mcp_entry()
        var hasSingle = false
        switch outcome {
        case let .listing(kind, list, next):
            o.kind = Self.kind(kind)
            entries = list.map { arena.entry($0) }
            o.next_cursor = arena.text(next ?? "")
        case let .bytes(data, size, version):
            o.bytes = arena.bytes(data)
            o.size = size
            o.version = arena.text(version)
        case let .done(entry, trashed):
            if let entry {
                single = arena.entry(entry)
                hasSingle = true
            }
            o.trashed = trashed
        case let .refused(refusal, at):
            o.refusal = Self.refusal(refusal)
            o.at = Self.at(at)
        }
        var json: UnsafeMutablePointer<CChar>?
        var length = 0
        let status: vl_mcp_status = entries.withUnsafeBufferPointer { buffer in
            withUnsafePointer(to: &single) { one in
                o.entries = buffer.baseAddress
                o.n_entries = buffer.count
                o.entry = hasSingle ? one : nil
                return vl_mcp_finish(prepared.call, &o, &json, &length)
            }
        }
        defer { vl_mcp_free(json) }
        guard status == VL_MCP_OK, let json,
              let result = try? JSONDecoder().decode(JSONValue.self, from: Data(bytes: json, count: length))
        else { return Self.error("The result couldn't be made.") }
        return result
    }

    /// An error the host makes itself, in the library's text-result shape.
    static func error(_ text: String) -> JSONValue {
        ["content": [["type": "text", "text": .string(text)]], "isError": true]
    }

    static func kind(_ k: FileEntry.Kind) -> vl_mcp_kind {
        switch k {
        case .file: vl_mcp_kind(VL_MCP_KIND_FILE)
        case .folder: vl_mcp_kind(VL_MCP_KIND_FOLDER)
        case .link: vl_mcp_kind(VL_MCP_KIND_LINK)
        }
    }

    static func at(_ a: FileAt) -> vl_mcp_at {
        switch a {
        case .path: vl_mcp_at(VL_MCP_AT_PATH)
        case .pathFolder: vl_mcp_at(VL_MCP_AT_PATH_FOLDER)
        case .to: vl_mcp_at(VL_MCP_AT_TO)
        case .toFolder: vl_mcp_at(VL_MCP_AT_TO_FOLDER)
        }
    }

    static func refusal(_ r: FileRefusal) -> vl_mcp_refusal {
        let value: Int = switch r {
        case .notFound: Int(VL_MCP_REFUSAL_NOT_FOUND)
        case .denied: Int(VL_MCP_REFUSAL_DENIED)
        case .exists: Int(VL_MCP_REFUSAL_EXISTS)
        case .changed: Int(VL_MCP_REFUSAL_CHANGED)
        case .notEmpty: Int(VL_MCP_REFUSAL_NOT_EMPTY)
        case .readOnly: Int(VL_MCP_REFUSAL_READ_ONLY)
        case .busy: Int(VL_MCP_REFUSAL_BUSY)
        case .unsupported: Int(VL_MCP_REFUSAL_UNSUPPORTED)
        case .tooLarge: Int(VL_MCP_REFUSAL_TOO_LARGE)
        case .isFolder: Int(VL_MCP_REFUSAL_IS_FOLDER)
        case .notFolder: Int(VL_MCP_REFUSAL_NOT_FOLDER)
        case .noSpace: Int(VL_MCP_REFUSAL_NO_SPACE)
        case .intoItself: Int(VL_MCP_REFUSAL_INTO_ITSELF)
        case .unavailable: Int(VL_MCP_REFUSAL_UNAVAILABLE)
        case .vaultNotFound: Int(VL_MCP_REFUSAL_VAULT_NOT_FOUND)
        case .vaultAmbiguous: Int(VL_MCP_REFUSAL_VAULT_AMBIGUOUS)
        case .isLink: Int(VL_MCP_REFUSAL_IS_LINK)
        case .badCursor: Int(VL_MCP_REFUSAL_BAD_CURSOR)
        case .failed: Int(VL_MCP_REFUSAL_FAILED)
        }
        return vl_mcp_refusal(value)
    }

    /// fs_list's search rule, the library's (ASCII letters in either case, every other byte exactly).
    public static func matches(_ search: String, _ name: String) -> Bool {
        search.withText { s, sl in name.withText { n, nl in vl_mcp_search_matches(s, sl, n, nl) } }
    }
}

/// C memory for one finish call, released after it.
final class Arena {
    private var blocks: [UnsafeMutableRawPointer] = []

    func bytes(_ data: Data) -> vl_mcp_text {
        guard !data.isEmpty else { return vl_mcp_text(data: nil, len: 0) }
        let block = UnsafeMutableRawPointer.allocate(byteCount: data.count, alignment: 1)
        data.copyBytes(to: block.assumingMemoryBound(to: UInt8.self), count: data.count)
        blocks.append(block)
        return vl_mcp_text(data: UnsafePointer(block.assumingMemoryBound(to: CChar.self)), len: data.count)
    }

    func text(_ s: String) -> vl_mcp_text { bytes(Data(s.utf8)) }

    func entry(_ e: FileEntry) -> vl_mcp_entry {
        vl_mcp_entry(name: text(e.name), path: text(e.path), kind: VLMcpFileTools.kind(e.kind), has_size: e.size != nil,
                     size: e.size ?? 0, has_modified: e.modified != nil, modified: e.modified ?? 0, version: text(e.version))
    }

    deinit { for b in blocks { b.deallocate() } }
}

extension vl_mcp_text {
    var bytes: Data {
        guard len > 0, let data else { return Data() }
        return Data(bytes: data, count: len)
    }

    var string: String { String(decoding: bytes, as: UTF8.self) }
}

extension String {
    func withText<R>(_ body: (UnsafePointer<CChar>?, Int) -> R) -> R {
        var copy = self
        return copy.withUTF8 { utf8 in utf8.withMemoryRebound(to: CChar.self) { body($0.baseAddress, $0.count) } }
    }
}
