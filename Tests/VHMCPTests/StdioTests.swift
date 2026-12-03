import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHMCP

/// The stdio transport in process: `StandardIO.lines` reading a pipe, `MCPBridge.run` serving it until it ends, and
/// the log beside it. (The `vaulthalla-mcp` executable itself is only `main.swift`'s wiring of these.)
@Suite struct StdioTests {
    private final class Collected: Sendable {
        let items = Mutex<[Data]>([])
        let lines = Mutex<[String]>([])
    }

    /// Worth: stdin split inside a JSON string (U+2028) or losing an unterminated last line, answers not one per line,
    /// a run that doesn't end with its input, or tool arguments in the log.
    @Test func servesNewlineDelimitedMessagesUntilTheInputEnds() async throws {
        let registry = TempRegistry()
        defer { registry.remove() }
        try registry.writer.add(Node(id: NodeID(rawValue: "node-u"), displayName: "Spare",
                                    endpoint: NodeEndpoint(host: "192.0.2.1")))

        let secret = "hunter2-\(UUID().uuidString)"
        let lines: [JSONValue] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "nodes_list", "arguments": [:]]],
            ["jsonrpc": "2.0", "id": 4, "method": "tools/call",
             "params": ["name": "vh_run", "arguments": ["node": "Spare", "command": .string("user create \(secret)")]]],
        ]
        var input = Data()
        for line in lines { input += try JSONEncoder().encode(line) + Data([0x0A]) }
        // U+2028 is legal inside a JSON string and must not split the line; the last line has no newline.
        input += Data("{\"jsonrpc\":\"2.0\",\"id\":\"line\u{2028}separator\",\"method\":\"ping\"}".utf8)
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: input)
        try pipe.fileHandleForWriting.close()

        let collected = Collected()
        let log = BridgeLog(minimum: .debug) { line in collected.lines.withLock { $0.append(line) } }
        let bridge = MCPBridge(registry: registry.store, connector: FakeConnector(daemons: [:]),
                               settings: Client.settings(), log: log) { data in
            collected.items.withLock { $0.append(data) }
        }
        try await SafetyNet.wait("the bridge ends with its input") {
            await bridge.run(lines: StandardIO.lines(from: pipe.fileHandleForReading))
        }

        let writes = collected.items.withLock { $0 }
        for data in writes {
            #expect(data.last == 0x0A && !data.dropLast().contains(0x0A), "one message per write, one line each")
        }
        let messages = try writes.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        let byID = Dictionary(messages.compactMap { m in m["id"].map { ($0, m) } }, uniquingKeysWith: { a, _ in a })
        #expect(messages.count == 5, "one answer per request, no notification without a change")
        #expect(byID[1]?["result"]?["serverInfo"]?["name"] == "vaulthalla-desktop")
        #expect(byID[2]?["result"]?["tools"]?.toolNames == ["nodes_list"])
        let rows = byID[3]?["result"]?["structuredContent"]?["nodes"]?.arrayValue
        #expect(rows?.first?["pairing"] == "unpaired" && rows?.first?["name"] == "Spare")
        #expect(byID[4]?["error"]?["code"] == -32602)  // no paired node offers vh_run
        #expect(byID["line\u{2028}separator"]?["result"] == [:])

        let logged = collected.lines.withLock { $0 }
        #expect(!logged.isEmpty)
        #expect(!logged.contains { $0.contains(secret) }, "the log never carries tool arguments")
    }
}
