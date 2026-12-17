public import Foundation
public import VHCore

// The file tools' contract: their definitions, how arguments are read, and how results look. Servers will offer the
// same tools from shared code: the C++ library vl-mcp (tools, prepare, finish) replaces ``SwiftFileTools`` behind
// ``FileToolsContract`` before this ships. Everything else (who may do what, the engine) stays the app's.
//
// Tools: fs_list {vault, path, limit?, cursor?, search?}, fs_read {vault, path, offset?, length?, encoding?},
// fs_write {vault, path, data, encoding?, replace_version?}, fs_mkdir {vault, path}, fs_copy {vault, path, to},
// fs_rename {vault, path, to} (also moves; never replaces), fs_delete {vault, path, recursive?, confirm} (destructive).

/// The seam: one implementation now, the library later.
public protocol FileToolsContract: Sendable {
    /// The file tools' definitions (MCP `Tool` objects), in order.
    func tools() -> [JSONValue]
    /// A typed request, or a finished result (bad arguments; a destructive call without confirm: needs_confirmation).
    func prepare(_ name: String, _ arguments: JSONValue) -> FilePrepared
    /// The MCP result of a request's outcome.
    func finish(_ request: FileToolRequest, _ outcome: FileToolOutcome) -> JSONValue
}

public enum FilePrepared: Sendable, Hashable {
    case request(FileToolRequest)
    case finished(JSONValue)
}

/// A vault named by an AI app: its name or id as `vaults_accessible_list` shows them.
public typealias VaultReference = String

public enum FileToolRequest: Sendable, Hashable {
    case list(vault: VaultReference, path: String, limit: Int, cursor: Int, search: String?)
    case read(vault: VaultReference, path: String, offset: UInt64, length: UInt64, base64: Bool)
    case write(vault: VaultReference, path: String, data: Data, replaceVersion: String?)
    case mkdir(vault: VaultReference, path: String)
    case copy(vault: VaultReference, path: String, to: String)
    case rename(vault: VaultReference, path: String, to: String)
    case delete(vault: VaultReference, path: String, recursive: Bool)

    public var tool: String {
        switch self {
        case .list: "fs_list"
        case .read: "fs_read"
        case .write: "fs_write"
        case .mkdir: "fs_mkdir"
        case .copy: "fs_copy"
        case .rename: "fs_rename"
        case .delete: "fs_delete"
        }
    }

    public var vault: VaultReference {
        switch self {
        case .list(let v, _, _, _, _), .read(let v, _, _, _, _), .write(let v, _, _, _), .mkdir(let v, _), .copy(let v, _, _),
             .rename(let v, _, _), .delete(let v, _, _): v
        }
    }
}

/// One entry as the tools show it.
public struct FileEntry: Sendable, Hashable {
    public enum Kind: String, Sendable { case file, folder, link }
    public var name: String
    public var path: String
    public var kind: Kind
    public var size: UInt64?
    /// ISO 8601 UTC.
    public var modified: String?
    /// A file's content version (what fs_write's replace_version takes).
    public var version: String?
    /// A link's target, shown, never followed.
    public var target: String?

    public init(name: String, path: String, kind: Kind, size: UInt64?, modified: String?, version: String?, target: String?) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modified = modified
        self.version = version
        self.target = target
    }
}

public enum FileToolOutcome: Sendable, Hashable {
    /// fs_list: the entries shown, how many there are in all (visible ones only), and the next page's cursor.
    case entries(FileEntry, [FileEntry], total: Int, next: Int?)
    /// fs_read: the file and the bytes of the range read.
    case bytes(FileEntry, offset: UInt64, data: Data, base64: Bool)
    /// A change was made; the entry it made or changed when there is one.
    case done(FileEntry?)
    case refused(FileRefusal, String)
}

public enum FileRefusal: String, Sendable, Hashable, CaseIterable {
    /// Missing, or hidden from the caller: the same either way.
    case notFound = "not_found"
    case denied
    case exists
    /// The file changed since it was read, or the vault while the request ran.
    case changed
    case notEmpty = "not_empty"
    case readOnly = "read_only"
    case busy
    case unsupported
    case tooLarge = "too_large"
}

/// The Swift stand-in for vl-mcp: deliberately thin.
public struct SwiftFileTools: FileToolsContract {
    public static let readCap: UInt64 = 1 << 20
    public static let writeCap = 4 << 20

    public init() {}

    public func tools() -> [JSONValue] { Self.order.compactMap { Self.definitions[$0] } }

    static let order = ["fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_rename", "fs_delete", "fs_copy"]

    public func prepare(_ name: String, _ arguments: JSONValue) -> FilePrepared {
        guard let definition = Self.definitions[name] else { return .finished(Self.error("unknown tool \(name)")) }
        guard case .object(let args) = arguments else { return .finished(Self.error("arguments must be an object")) }
        let known = Set(definition["inputSchema"]?["properties"]?.objectValue?.keys.map { $0 } ?? [])
        if let stray = args.keys.sorted().first(where: { !known.contains($0) }) {
            return .finished(Self.error("unknown argument '\(stray)' for \(name)"))
        }
        func text(_ key: String) -> Result<String?, Finished> {
            guard let v = args[key], !v.isNull else { return .success(nil) }
            if key == "vault", let n = v.integerValue { return .success(String(n)) }
            guard let s = v.stringValue else { return .failure(Finished(Self.error("\(key) must be a string"))) }
            return .success(s)
        }
        func number(_ key: String) -> Result<Int64?, Finished> {
            guard let v = args[key], !v.isNull else { return .success(nil) }
            guard let n = v.integerValue, n >= 0 else { return .failure(Finished(Self.error("\(key) must be a whole number >= 0"))) }
            return .success(n)
        }
        do throws(Finished) {
            for key in (definition["inputSchema"]?["required"]?.arrayValue ?? []).compactMap(\.stringValue)
            where try text(key).get() == nil {
                return .finished(Self.error("\(key) is required"))
            }
            let vault = try text("vault").get() ?? ""
            let path = try text("path").get() ?? ""
            switch name {
            case "fs_list":
                let limit = Int(try number("limit").get() ?? 200)
                guard (1 ... 1000).contains(limit) else { return .finished(Self.error("limit must be 1 to 1000")) }
                let cursorText = try text("cursor").get()
                guard let cursor = cursorText == nil ? 0 : Int(cursorText!), cursor >= 0 else {
                    return .finished(Self.error("cursor must be one a previous fs_list returned"))
                }
                let search = try text("search").get()?.trimmingCharacters(in: .whitespacesAndNewlines)
                return .request(.list(vault: vault, path: path, limit: limit, cursor: cursor,
                                      search: search?.isEmpty == true ? nil : search))
            case "fs_read":
                let offset = UInt64(try number("offset").get() ?? 0)
                let length = UInt64(try number("length").get() ?? Int64(Self.readCap))
                guard length >= 1, length <= Self.readCap else { return .finished(Self.error("length must be 1 to 1048576")) }
                let encoding = try text("encoding").get() ?? "auto"
                guard ["auto", "base64"].contains(encoding) else { return .finished(Self.error("encoding must be one of: auto, base64")) }
                return .request(.read(vault: vault, path: path, offset: offset, length: length, base64: encoding == "base64"))
            case "fs_write":
                let encoding = try text("encoding").get() ?? "text"
                guard ["text", "base64"].contains(encoding) else { return .finished(Self.error("encoding must be one of: text, base64")) }
                let raw = try text("data").get() ?? ""
                let data: Data
                if encoding == "base64" {
                    guard let decoded = Data(base64Encoded: raw) else { return .finished(Self.error("data isn't valid base64")) }
                    data = decoded
                } else {
                    data = Data(raw.utf8)
                }
                return .request(.write(vault: vault, path: path, data: data, replaceVersion: try text("replace_version").get()))
            case "fs_mkdir":
                return .request(.mkdir(vault: vault, path: path))
            case "fs_copy":
                return .request(.copy(vault: vault, path: path, to: try text("to").get() ?? ""))
            case "fs_rename":
                return .request(.rename(vault: vault, path: path, to: try text("to").get() ?? ""))
            case "fs_delete":
                var recursive = false
                if let r = args["recursive"], !r.isNull {
                    guard let b = r.boolValue else { return .finished(Self.error("recursive must be true or false")) }
                    recursive = b
                }
                // The node's MCP gate: a destructive command never runs on an agent's say-so alone.
                if let confirm = args["confirm"], !confirm.isNull {
                    guard case .object(let c) = confirm else {
                        return .finished(Self.error("confirm must be an object, e.g. {\"destructive\": true}"))
                    }
                    for (key, value) in c where key != "destructive" {
                        _ = value
                        return .finished(Self.error("fs_delete has no confirmation '\(key)': it never asks for one."))
                    }
                    if let d = c["destructive"], d != true, d != false {
                        return .finished(Self.error("confirm.destructive must be true"))
                    }
                }
                guard args["confirm"]?["destructive"] == true else {
                    return .finished(Self.needsConfirmation(tool: name, message: "fs_delete is destructive: Delete a file or a directory tree. Nothing was run."))
                }
                return .request(.delete(vault: vault, path: path, recursive: recursive))
            default:
                return .finished(Self.error("unknown tool \(name)"))
            }
        } catch {
            return .finished(error.result)
        }
    }

    struct Finished: Error {
        var result: JSONValue
        init(_ result: JSONValue) { self.result = result }
    }

    public func finish(_ request: FileToolRequest, _ outcome: FileToolOutcome) -> JSONValue {
        switch outcome {
        case .refused(let code, let words):
            return Self.result(text: "\(request.tool) refused (\(code.rawValue)): \(words)", isError: true)
        case let .entries(at, entries, total, next):
            var body: JSONObject = ["path": .string(at.path), "entry": Self.json(at), "entries": .array(entries.map(Self.json)),
                                    "total": .integer(Int64(total))]
            if let next { body["cursor"] = .string(String(next)) }
            return Self.result(text: Self.pretty(.object(body)), isError: false)
        case let .bytes(entry, offset, data, forceBase64):
            let text = forceBase64 ? nil : String(data: data, encoding: .utf8).flatMap { $0.contains("\u{0}") ? nil : $0 }
            var body: JSONObject = [
                "entry": Self.json(entry), "offset": .integer(Int64(offset)), "length": .integer(Int64(data.count)),
                "eof": .bool(offset + UInt64(data.count) >= (entry.size ?? 0)),
                "encoding": .string(text == nil ? "base64" : "text"),
                "data": .string(text ?? data.base64EncodedString()),
            ]
            body["version"] = entry.version.map { .string($0) } ?? .null
            return Self.result(text: Self.pretty(.object(body)), isError: false)
        case .done(let entry):
            var body: JSONObject = ["done": true]
            if let entry { body["entry"] = Self.json(entry) }
            return Self.result(text: Self.pretty(.object(body)), isError: false)
        }
    }

    // MARK: shapes (Catalog.cpp: textResult, errorResult, needsConfirmation)

    static func result(text: String, isError: Bool) -> JSONValue {
        ["content": [["type": "text", "text": .string(text)]], "isError": .bool(isError)]
    }

    static func error(_ text: String) -> JSONValue { result(text: text, isError: true) }

    static func needsConfirmation(tool: String, message: String) -> JSONValue {
        let structured: JSONValue = [
            "needs_confirmation": "destructive", "confirm_options": ["destructive"], "command": .string(tool),
            "message": .string(message),
            "how_to_confirm": .string("Nothing was changed. Show this message to the human and ask whether to go ahead. Only if they explicitly approve, call \(tool) again with the same arguments and \"confirm\": {\"destructive\": true}. Never set confirm without that approval."),
        ]
        return ["content": [["type": "text", "text": .string(pretty(structured))]], "structuredContent": structured,
                "isError": true]
    }

    static func json(_ e: FileEntry) -> JSONValue {
        var o: JSONObject = ["name": .string(e.name), "path": .string(e.path), "kind": .string(e.kind.rawValue)]
        o["size"] = e.size.map { .integer(Int64(clamping: $0)) } ?? .null
        o["modified"] = e.modified.map { .string($0) } ?? .null
        o["version"] = e.version.map { .string($0) } ?? .null
        if let target = e.target { o["target"] = .string(target) }
        return .object(o)
    }

    static func pretty(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // MARK: definitions

    static func annotations(_ effect: String, title: String) -> JSONValue {
        [
            "title": .string(title), "readOnlyHint": .bool(effect == "read"),
            "destructiveHint": .bool(effect == "destructive"), "idempotentHint": .bool(effect == "read"),
            "openWorldHint": false,
        ]
    }

    static let vaultField: JSONValue = ["type": ["string", "integer"], "description": "The vault (a vault name or id)"]

    static func field(_ type: String, _ description: String) -> JSONValue {
        ["type": .string(type), "description": .string(description)]
    }

    static let destructiveConfirm: JSONValue = [
        "type": "object",
        "description": "destructive: the MCP acknowledgement every call of this command needs. Set one ONLY after the human explicitly approved this exact action in this conversation, normally after a call without it returned needs_confirmation.",
        "properties": ["destructive": ["type": "boolean", "const": true,
                                       "description": "Acknowledges that this destructive command may be run; required on every call."]],
        "additionalProperties": false,
    ]

    static func tool(_ name: String, _ description: String, effect: String, _ properties: [(String, JSONValue)],
                     required: [String]) -> JSONValue {
        var props: JSONObject = [:]
        for (k, v) in properties { props[k] = v }
        var text = description + "\nEffect: \(effect)."
        if effect == "destructive" {
            props["confirm"] = destructiveConfirm
            text += " Destructive: refused until the human approves and you call with confirm: {\"destructive\": true}."
        }
        return [
            "name": .string(name), "title": .string(description), "description": .string(text),
            "inputSchema": ["type": "object", "properties": .object(props), "additionalProperties": false,
                            "required": .array(required.map { .string($0) })],
            "annotations": annotations(effect, title: description),
        ]
    }

    static let path = field("string", "Vault path, e.g. /docs/report.pdf")

    static let definitions: [String: JSONValue] = [
        "fs_list": tool("fs_list", "List a directory (or show one file); with search, entries below it by name.", effect: "read", [
            ("vault", vaultField), ("path", path),
            ("limit", ["type": "integer", "minimum": 1, "maximum": 1000, "description": "Entries per page (default 200)"]),
            ("cursor", field("string", "The cursor a previous page returned")),
            ("search", field("string", "Names containing this, anywhere below path (case and accents ignored)")),
        ], required: ["vault", "path"]),
        "fs_read": tool("fs_read", "Read a file, or a byte range of it (at most 1 MiB per call).", effect: "read", [
            ("vault", vaultField), ("path", path),
            ("offset", ["type": "integer", "minimum": 0, "description": "First byte (default 0)"]),
            ("length", ["type": "integer", "minimum": 1, "maximum": 1_048_576, "description": "Bytes (default 1 MiB)"]),
            ("encoding", ["type": "string", "enum": ["auto", "base64"], "description": "auto: text when the bytes are text, else base64"]),
        ], required: ["vault", "path"]),
        "fs_write": tool("fs_write", "Create or replace a file with the given bytes (at most 4 MiB). Replacing needs the version last read.", effect: "write", [
            ("vault", vaultField), ("path", path), ("data", field("string", "The bytes: text, or base64 with encoding base64")),
            ("encoding", ["type": "string", "enum": ["text", "base64"], "description": "How data is given (default text)"]),
            ("replace_version", field("string", "To replace an existing file: its version as fs_read or fs_list gave it")),
        ], required: ["vault", "path", "data"]),
        "fs_mkdir": tool("fs_mkdir", "Create a directory.", effect: "write", [("vault", vaultField), ("path", path)],
                         required: ["vault", "path"]),
        "fs_rename": tool("fs_rename", "Rename or move an entry to a new path; never replaces one.", effect: "write", [
            ("vault", vaultField), ("path", path), ("to", field("string", "The new path, name included")),
        ], required: ["vault", "path", "to"]),
        "fs_delete": tool("fs_delete", "Delete a file or a directory tree.", effect: "destructive", [
            ("vault", vaultField), ("path", path),
            ("recursive", field("boolean", "Needed for a folder that isn't empty")),
        ], required: ["vault", "path"]),
        "fs_copy": tool("fs_copy", "Copy an entry or tree to a new path; never replaces one.", effect: "write", [
            ("vault", vaultField), ("path", path), ("to", field("string", "The copy's path, name included")),
        ], required: ["vault", "path", "to"]),
    ]
}
