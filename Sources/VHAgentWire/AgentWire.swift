public import Foundation
public import VHCore

/// The local wire between `vaulthalla-mcp` and the running app (design/lite-node.md, "Access: one owner", part B): how
/// an AI app's tools for this Mac's own vaults reach the app, which alone decides and acts. The bridge carries; it holds
/// no vault key, engine or grant.
///
/// One request per connection over a Unix domain socket in the App Group container (``AgentSocketLocation``): the bridge
/// connects, checks the app's code signature, sends one frame and reads one frame back. A frame is a 4-byte big-endian
/// length and that many bytes of JSON (``AgentFrame``), at most ``AgentWire/maxFrame`` either way.
///
/// ```json
/// {"v": 1, "client": "claude-code", "method": "tools/list"}
/// {"v": 1, "client": "codex", "method": "tools/call", "name": "mac_read", "arguments": {"vault": "...", "path": "/a"}}
/// ```
///
/// Answers: `{"v": 1, "tools": [...]}` for a list, `{"v": 1, "result": {...}}` (an MCP tool result, passed on as it
/// came) for a call, or `{"v": 1, "refused": "<words>", "reason": "<code>"}` when the app turned the whole request away
/// (paused, busy, an unknown client or version).
public enum AgentWire {
    /// The wire's version. A side that meets another refuses the request in words; nothing is guessed.
    public static let version = 1
    /// The largest frame either side sends or accepts: a read's 1 MiB as base64 with room to spare, and a write's 4 MiB.
    public static let maxFrame = 8 << 20

    /// Why the app turned a whole request away.
    public enum Refusal: String, Sendable, Codable, CaseIterable {
        /// The app is locked with AI apps paused (Settings ▸ Security).
        case paused
        /// Too many requests at once.
        case busy
        /// Not a request this version reads.
        case malformed
        /// Another wire version.
        case version
        /// No `client`, or one this version doesn't know.
        case unknownClient = "unknown_client"
        /// The request took longer than the app allows.
        case timedOut = "timed_out"
        /// This Mac's vaults aren't offered (the feature is off, or the app is closing).
        case unavailable
    }
}

/// One request from the bridge.
public struct AgentRequest: Sendable, Hashable, Codable {
    public enum Method: String, Sendable, Hashable, Codable {
        case list = "tools/list"
        case call = "tools/call"
    }

    public var v: Int
    /// The AI app the bridge serves (`--client`), as `AgentClient.rawValue`. Kept as text so an unknown one is refused
    /// by the app in words rather than failing to decode.
    public var client: String
    public var method: Method
    public var name: String?
    public var arguments: JSONValue?

    public init(client: AgentClient, method: Method, name: String? = nil, arguments: JSONValue? = nil) {
        v = AgentWire.version
        self.client = client.rawValue
        self.method = method
        self.name = name
        self.arguments = arguments
    }

    public var agent: AgentClient? { AgentClient(rawValue: client) }
}

/// The app's answer to one request.
public struct AgentAnswer: Sendable, Hashable, Codable {
    public var v: Int
    /// `tools/list`: the tool definitions this app may use now (MCP `Tool` objects).
    public var tools: [JSONValue]?
    /// `tools/call`: the MCP tool result.
    public var result: JSONValue?
    /// The whole request was turned away: in words, for the AI app.
    public var refused: String?
    public var reason: AgentWire.Refusal?

    public init(tools: [JSONValue]) {
        v = AgentWire.version
        self.tools = tools
    }

    public init(result: JSONValue) {
        v = AgentWire.version
        self.result = result
    }

    public init(refused words: String, reason: AgentWire.Refusal) {
        v = AgentWire.version
        refused = words
        self.reason = reason
    }
}

/// The frame both sides write: a 4-byte big-endian length, then the JSON.
public enum AgentFrame {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    public static func encode(_ value: some Encodable) throws(AgentWireError) -> Data {
        let body: Data
        do { body = try encoder.encode(value) } catch { throw .malformed }
        guard body.count <= AgentWire.maxFrame else { throw .tooLarge }
        var frame = Data(capacity: body.count + 4)
        let n = UInt32(body.count).bigEndian
        withUnsafeBytes(of: n) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    /// The declared length of a frame from its 4-byte header; refused past ``AgentWire/maxFrame`` before anything more
    /// is read.
    public static func length(header: Data) throws(AgentWireError) -> Int {
        guard header.count == 4 else { throw .malformed }
        let n = header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard n <= UInt32(AgentWire.maxFrame) else { throw .tooLarge }
        return Int(n)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from body: Data) throws(AgentWireError) -> T {
        do { return try JSONDecoder().decode(type, from: body) } catch { throw .malformed }
    }
}

/// What went wrong on the wire, in words that never carry a path, a name or content.
public enum AgentWireError: Error, Hashable, Sendable, CustomStringConvertible {
    /// Nothing listens: the app isn't running (or doesn't offer this Mac's vaults).
    case appNotRunning
    /// The peer isn't who it must be (``PeerCheck``).
    case peerRefused(String)
    case tooLarge
    case malformed
    case timedOut
    /// The other side closed the connection before a whole frame.
    case closed
    /// The socket's path doesn't fit a Unix socket address (104 bytes).
    case pathTooLong
    /// The socket's folder isn't this user's alone, or isn't a folder.
    case unsafeDirectory(String)
    case system(String, Int32)

    public var description: String {
        switch self {
        case .appNotRunning: "Vaulthalla isn't running"
        case .peerRefused(let why): "the other side isn't Vaulthalla's own (\(why))"
        case .tooLarge: "a message was larger than allowed"
        case .malformed: "a message couldn't be read"
        case .timedOut: "the other side took too long"
        case .closed: "the connection closed early"
        case .pathTooLong: "the socket's path is too long for this Mac"
        case .unsafeDirectory(let why): "the socket's folder isn't safe (\(why))"
        case .system(let call, let code): "\(call) failed (errno \(code))"
        }
    }
}
