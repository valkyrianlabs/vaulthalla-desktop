import Foundation
import Testing
import VHCore
@testable import VHVaultAgents

/// Worth: catches This Mac's `vaults_accessible_list` drifting from a node's (the bridge would then list two variants,
/// and an AI app would see This Mac as something other than a node), and its rows leaving the server's AccessibleVault
/// shape for the fields that exist here. Pinned to a fixture taken from the server's catalog, and to the vendored ws
/// contract's model.
@Suite struct ThisMacCatalogTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent()

    @Test func vaultsAccessibleListIsANodesDefinitionExactly() throws {
        let data = try Data(contentsOf: Self.root.appending(path: "Fixtures/vaults_accessible_list.json"))
        let fixture = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(ThisMacCatalog.vaultsList == fixture["tool"])
    }

    @Test func itsRowsKeepTheServersFieldTypes() async throws {
        let contract = Self.root.deletingLastPathComponent().deletingLastPathComponent().appending(path: "contract/wsContract.json")
        let ws = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: contract))
        let model = try #require(ws["models"]?.arrayValue?.first { $0["name"] == "AccessibleVault" })
        var types: [String: [JSONValue]] = [:]
        for field in model["fields"]?.arrayValue ?? [] {
            if let name = field["name"]?.stringValue { types[name] = field["types"]?.arrayValue ?? [] }
        }
        let h = try Harness()
        let v = try TestVault(name: "Notes")
        h.source.add(v)
        try h.grants.setRole(.basic("reader"), for: .codex, on: v.uid)
        let row = try #require(try await h.body("vaults_accessible_list", [:])["vaults"]?.arrayValue?.first?.objectValue)
        let thisMacOnly: Set<String> = ["role", "in_finder"]
        for (key, value) in row {
            if thisMacOnly.contains(key) {
                #expect(types[key] == nil, "\(key) is the server's now: follow its meaning")
                continue
            }
            let want = try #require(types[key], "\(key) isn't an AccessibleVault field")
            let have: JSONValue = switch value {
            case .string: "string"
            case .bool: "boolean"
            case .integer: "integer"
            case .array: "array"
            case .object: "object"
            default: "null"
            }
            #expect(want.contains(have), "\(key): \(have) is not \(want)")
        }
        #expect(row["via"] == ["vault_role"])
    }

    @Test func theFileToolsAreTheContractsAndOfferedByPermission() {
        let files = SwiftFileTools()
        #expect(files.tools().compactMap { $0["name"]?.stringValue }
            == ["fs_list", "fs_read", "fs_write", "fs_mkdir", "fs_rename", "fs_delete", "fs_copy"])
        let delete = files.tools().first { $0["name"] == "fs_delete" }
        #expect(delete?["annotations"]?["destructiveHint"] == true)
        #expect(delete?["inputSchema"]?["properties"]?["confirm"]?["properties"]?["destructive"]?["const"] == true)
        #expect(ThisMacCatalog.offered([], anyGrant: false, files: files).isEmpty)
        #expect(ThisMacCatalog.offered([], anyGrant: true, files: files).compactMap { $0["name"]?.stringValue } == ["vaults_accessible_list"])
    }
}
