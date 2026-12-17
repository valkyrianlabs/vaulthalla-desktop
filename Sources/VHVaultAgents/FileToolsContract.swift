public import Foundation
public import VHCore
import VLMcp

// The file tools, vl-mcp's (`VLMcp`, the C API of the library vaulthalla-server shares): their definitions, how a call's
// arguments become a request, and the flow from a request to its result (`vl_mcp_run`), which asks the app's host
// (``FileHost``) every question of storage and permission. The app runs prepare and the flow for every call
// (``ThisMacTools``): the bridge carries the call as it came and validates nothing, so nothing here trusts it.

/// vl-mcp through its C API.
enum VLMcpFileTools {
    /// The library's tools, by name.
    static let names = ["fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_copy", "fs_rename", "fs_delete"]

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
    private static func any(_ offered: Set<String>) -> Bool { !offered.isDisjoint(with: names) }

    /// The definitions (MCP `Tool` objects) of the tools named in `offered`, in the library's order.
    static func tools(offered: Set<String>) -> [JSONValue] {
        guard any(offered) else { return [] }
        var json: UnsafeMutablePointer<CChar>?
        var length = 0
        let status = withOptions(offered) { vl_mcp_tools($0, &json, &length, nil) }
        defer { vl_mcp_free(json) }
        guard status == VL_MCP_OK, let json else { return [] }
        return (try? JSONDecoder().decode([JSONValue].self, from: Data(bytes: json, count: length))) ?? []
    }

    /// A request to run, or the finished result (an unknown or unoffered tool, bad arguments, a path with `.`, `..` or
    /// `//`, too much data, fs_delete without the human's confirmation).
    static func prepare(_ name: String, _ arguments: JSONValue, offered: Set<String>) -> FilePrepared {
        guard any(offered), offered.contains(name) else { return .finished(error("unknown tool \(name)")) }
        guard let args = try? JSONEncoder().encode(arguments) else { return .finished(error("arguments must be an object")) }
        var call: OpaquePointer?
        let status = withOptions(offered) { options in
            name.withText { n, nl in
                args.withUnsafeBytes { a in
                    vl_mcp_prepare(n, nl, a.baseAddress?.assumingMemoryBound(to: CChar.self), a.count, options, &call, nil)
                }
            }
        }
        guard status == VL_MCP_OK, let call else {
            vl_mcp_call_free(call)
            return .finished(error("arguments must be an object"))
        }
        guard vl_mcp_call_is_request(call) else {
            defer { vl_mcp_call_free(call) }
            var json: UnsafeMutablePointer<CChar>?
            var length = 0
            let status = vl_mcp_call_result(call, &json, &length)
            defer { vl_mcp_free(json) }
            guard status == VL_MCP_OK, let result = decode(json, length) else {
                return .finished(error("The call couldn't be answered."))
            }
            return .finished(result)
        }
        return .request(PreparedFileCall(call: call))
    }

    /// The flow of `prepared` on `host`, finished: the result, and its refusal (none when done) and what that is about.
    static func run(_ prepared: PreparedFileCall, on host: inout vl_mcp_host) -> FileRunResult {
        var json: UnsafeMutablePointer<CChar>?
        var length = 0
        var refusal = vl_mcp_refusal(VL_MCP_REFUSAL_FAILED)
        var at = vl_mcp_at(VL_MCP_AT_PATH)
        let status = vl_mcp_run(prepared.call, &host, &json, &length, &refusal, &at)
        defer { vl_mcp_free(json) }
        guard status == VL_MCP_OK, let result = decode(json, length) else {
            return FileRunResult(result: error("The call couldn't be answered."), refusal: "failed", at: "path")
        }
        return FileRunResult(result: result, refusal: vl_mcp_refusal_name(refusal).map { String(cString: $0) } ?? "failed",
                             at: name(of: at))
    }

    static func name(of at: vl_mcp_at) -> String {
        switch Int(at) {
        case VL_MCP_AT_PATH_FOLDER: "path_folder"
        case VL_MCP_AT_TO: "to"
        case VL_MCP_AT_TO_FOLDER: "to_folder"
        default: "path"
        }
    }

    private static func decode(_ json: UnsafeMutablePointer<CChar>?, _ length: Int) -> JSONValue? {
        guard let json else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(bytes: json, count: length))
    }

    /// An error the host makes itself, in the library's text-result shape.
    static func error(_ text: String) -> JSONValue {
        ["content": [["type": "text", "text": .string(text)]], "isError": true]
    }
}

enum FilePrepared: Sendable {
    case request(PreparedFileCall)
    case finished(JSONValue)
}

/// A request as the library validated it: the call `vl_mcp_run` runs. Freed when the last holder lets go, after its run.
final class PreparedFileCall: @unchecked Sendable {
    let call: OpaquePointer

    init(call: OpaquePointer) { self.call = call }

    deinit { vl_mcp_call_free(call) }
}

/// What a run answered: the CallToolResult, and for the log and tests the refusal's name ("done" when none) and which
/// of the request's paths it is about.
struct FileRunResult: Sendable {
    var result: JSONValue
    var refusal: String
    var at: String
}

/// C memory a host hands back to a library, kept until ``reset()`` (at the library's next callback) or the arena goes.
final class CArena {
    private var blocks: [UnsafeMutableRawPointer] = []

    func reset() {
        for b in blocks { b.deallocate() }
        blocks.removeAll(keepingCapacity: true)
    }

    deinit { reset() }

    /// A copy of `bytes`; nil when empty.
    func copy(_ bytes: UnsafeRawBufferPointer) -> UnsafePointer<CChar>? {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return nil }
        let block = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 1)
        block.copyMemory(from: base, byteCount: bytes.count)
        blocks.append(block)
        return UnsafePointer(block.assumingMemoryBound(to: CChar.self))
    }

    func cString(_ s: String) -> (UnsafePointer<CChar>?, Int) {
        var s = s
        return s.withUTF8 { (copy(UnsafeRawBufferPointer($0)), $0.count) }
    }

    func text(_ s: String) -> vl_mcp_text {
        let (p, n) = cString(s)
        return vl_mcp_text(data: p, len: n)
    }

    func bytes(_ data: Data) -> vl_mcp_text {
        let p = data.withUnsafeBytes { copy($0) }
        return vl_mcp_text(data: p, len: p == nil ? 0 : data.count)
    }

    /// A copy of `items` (plain C structs); nil when empty.
    func array<T>(_ items: [T]) -> UnsafePointer<T>? {
        guard !items.isEmpty else { return nil }
        let block = UnsafeMutablePointer<T>.allocate(capacity: items.count)
        block.initialize(from: items, count: items.count)
        blocks.append(UnsafeMutableRawPointer(block))
        return UnsafePointer(block)
    }

    func one<T>(_ item: T) -> UnsafePointer<T>? { array([item]) }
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
