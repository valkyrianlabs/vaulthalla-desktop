import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHTransport

/// `DeviceHTTPClient`'s request shapes against the device listener in memory (``MemoryNode`` behind its own
/// URLSession): `/download/content` with a range, the query's encoding, `/mcp`. Its trust (the identity presented,
/// the pins, the 403 URLSession hides) is `LaneTrustTests`' integration test.
///
/// Worth: catches a range header or query the daemon would read differently (a `+` read as a space), and MCP
/// messages sent without their JSON headers or answers misread.
@Suite struct DeviceHTTPClientTests {
    static let blob = Data((0..<4096).map { UInt8(($0 * 7 + 3) % 256) })

    /// Serves `blob` at `/download/content` (honouring one `bytes=a-b` range) and echoes `/mcp` calls.
    static let handler: HTTPTestServer.Handler = { request in
        if request.target.hasPrefix("/download/content") {
            guard let range = request.header("Range") else {
                return .init(status: 200, headers: ["Content-Type": "application/octet-stream"], body: blob)
            }
            let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
            guard bounds.count == 2, bounds[0] <= bounds[1], bounds[1] < blob.count else {
                return .init(status: 416)
            }
            return .init(status: 206, headers: ["Content-Range": "bytes \(bounds[0])-\(bounds[1])/\(blob.count)"],
                         body: blob[bounds[0]...bounds[1]])
        }
        if request.target == "/mcp", request.method == "POST" {
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: request.body),
                  let id = message["id"]
            else { return .init(status: 202) }
            let answer: JSONValue = ["jsonrpc": "2.0", "id": id, "result": ["echo": message["method"] ?? .null]]
            return .init(status: 200, headers: ["Content-Type": "application/json"],
                         body: try! JSONEncoder().encode(answer))
        }
        return .init(status: 404)
    }

    @Test func downloadsARange() async throws {
        let server = MemoryNode.start(Self.handler)
        defer { server.stop() }
        let http = try server.http()
        defer { http.invalidate() }

        let (whole, full) = try await http.download(vaultID: 7, path: "/docs/blob.bin")
        #expect(full.statusCode == 200)
        #expect(whole == Self.blob)

        let (part, partial) = try await http.download(vaultID: 7, path: "/docs/blob.bin", range: 100...1123)
        #expect(partial.statusCode == 206)
        #expect(partial.value(forHTTPHeaderField: "Content-Range") == "bytes 100-1123/4096")
        #expect(part == Self.blob[100...1123])
        // The daemon's query shape arrived.
        #expect(server.requests.last?.target == "/download/content?vault_id=7&path=/docs/blob.bin")
        #expect(server.requests.last?.header("Range") == "bytes=100-1123")
    }

    @Test func encodesPlusAndSpacesInTheQuery() async throws {
        let server = MemoryNode.start(Self.handler)
        defer { server.stop() }
        let http = try server.http()
        defer { http.invalidate() }

        _ = try await http.download(vaultID: 1, path: "/a+b c.txt")
        #expect(server.requests.last?.target == "/download/content?vault_id=1&path=/a%2Bb%20c.txt")
    }

    @Test func postsMCPMessagesAsJSON() async throws {
        let server = MemoryNode.start(Self.handler)
        defer { server.stop() }
        let http = try server.http()
        defer { http.invalidate() }

        let (status, body) = try await http.mcp(["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
                                                protocolVersion: "2025-11-25")
        #expect(status == 200)
        #expect(body?["result"]?["echo"] == "tools/list")
        let request = try #require(server.requests.last)
        #expect(request.header("Content-Type") == "application/json")
        #expect(request.header("Accept")?.contains("application/json") == true)
        #expect(request.header("MCP-Protocol-Version") == "2025-11-25")

        let notified = try await http.mcp(["jsonrpc": "2.0", "method": "notifications/initialized"])
        #expect(notified.status == 202)
        #expect(notified.body == nil)
    }
}
