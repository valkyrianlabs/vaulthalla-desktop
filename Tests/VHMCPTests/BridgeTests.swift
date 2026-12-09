import Foundation
import Testing
import VHContract
import VHCore
@testable import VHMCP

/// The bridge's MCP surface against in-memory daemons (`FakeTransport`): aggregation, routing, pass-through,
/// cancellation, deadlines and offline nodes. Time is a ``ManualClock`` where it matters; nothing waits for it to pass.
@Suite struct BridgeTests {
    let registry = TempRegistry()
    let alpha = FakeDaemon(name: "alpha", tools: Catalog.standard)
    let beta = FakeDaemon(name: "beta", tools: Catalog.standard)

    private func client(settings: MCPBridge.Settings = Client.settings()) throws -> Client {
        try registry.writer.add(TempRegistry.paired("node-a", name: "Alpha"))
        try registry.writer.add(TempRegistry.paired("node-b", name: "Beta"))
        return Client(registry: registry.store,
                      connector: FakeConnector(daemons: [NodeID(rawValue: "node-a"): alpha,
                                                         NodeID(rawValue: "node-b"): beta]),
                      settings: settings)
    }

    /// Worth: a client that gets an unsupported MCP revision, no listChanged, or icons on a revision without them.
    @Test func initializeNegotiatesAndAdvertisesListChanged() async throws {
        defer { registry.remove() }
        let client = try client()
        let reply = try await client.request("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:]])
        #expect(reply["result"]?["protocolVersion"] == "2025-06-18")
        #expect(reply["result"]?["capabilities"]?["tools"]?["listChanged"] == true)
        #expect(reply["result"]?["serverInfo"]?["name"] == "vaulthalla-desktop")
        #expect(reply["result"]?["instructions"]?.stringValue?.contains("node argument") == true)

        let unknown = try await client.request("initialize", ["protocolVersion": "1999-01-01"])
        #expect(unknown["result"]?["protocolVersion"] == "2025-11-25")

        // The logo is declared the way MCP 2025-11-25 defines it, and only from that revision on: PNG data URIs that
        // are the app icon's own files, so a client shows it without fetching anything.
        #expect(reply["result"]?["serverInfo"]?["icons"] == nil)
        let info = unknown["result"]?["serverInfo"]
        #expect(info?["websiteUrl"] == "https://vaulthalla.io")
        let icons = try #require(info?["icons"]?.arrayValue)
        let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "App/Vaulthalla/Assets.xcassets/AppIcon.appiconset")
        let expected = [("64x64", "icon_32x32@2x.png"), ("128x128", "icon_128x128.png")]
        #expect(icons.count == expected.count)
        for (icon, (size, file)) in zip(icons, expected) {
            #expect(icon["mimeType"] == "image/png")
            #expect(icon["sizes"] == [.string(size)])
            let src = try #require(icon["src"]?.stringValue)
            #expect(src.hasPrefix("data:image/png;base64,"))
            let bytes = try #require(Data(base64Encoded: String(src.dropFirst("data:image/png;base64,".count))))
            #expect(bytes == (try Data(contentsOf: assets.appending(path: file))))
        }
        #expect(try await client.request("ping")["result"] == [:])
        #expect(try await client.request("resources/list")["error"]?["code"] == -32601)
    }

    /// Worth: a malformed line left unanswered, answered with the wrong JSON-RPC code, or reaching a node.
    @Test func malformedInputGetsJSONRPCErrors() async throws {
        defer { registry.remove() }
        let client = try client()
        await client.sendRaw("{not json")
        await client.sendRaw(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)
        await client.sendRaw(#"{"jsonrpc":"2.0","id":{"x":1},"method":"ping"}"#)
        await client.sendRaw("   ")
        let errors = client.messages.compactMap { $0["error"]?["code"]?.integerValue }
        #expect(errors == [-32700, -32600, -32600])
        // Nothing reached a node.
        #expect(alpha.methods.isEmpty && beta.methods.isEmpty)
    }

    /// Worth: node tools listed without the required node argument, with changed annotations, or with key/ambiguous tools.
    @Test func toolsListAggregatesNodesWithANodeArgument() async throws {
        defer { registry.remove() }
        alpha.set { $0.tools = Catalog.standard + [Catalog.keyExport, Catalog.declaresNode, Catalog.nodesList] }
        let client = try client()
        try await client.initialize()
        let tools = try await client.tools()

        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vaults_delete"])
        for tool in tools.dropFirst() {
            let original = try #require(Catalog.standard.first { $0["name"] == tool["name"] })
            // Annotations pass through unchanged; the node argument is required and comes first.
            #expect(tool["annotations"] == original["annotations"])
            #expect(tool["inputSchema"]?["required"]?.arrayValue?.first == "node")
            #expect(tool["inputSchema"]?["properties"]?["node"]?["type"] == "string")
            let nodeHelp = tool["inputSchema"]?["properties"]?["node"]?["description"]?.stringValue ?? ""
            #expect(nodeHelp.contains("Alpha (node-a)") && nodeHelp.contains("Beta (node-b)"))
            // Everything else in the schema is the node's.
            for (key, value) in original["inputSchema"]?["properties"]?.objectValue ?? [:] {
                #expect(tool["inputSchema"]?["properties"]?[key] == value)
            }
            #expect(tool["description"] == original["description"])
        }
        let vaultsDelete = try #require(tools.first { $0["name"] == "vaults_delete" })
        #expect(vaultsDelete["inputSchema"]?["required"] == ["node", "name"])
        #expect(vaultsDelete["inputSchema"]?["additionalProperties"] == false)
    }

    /// Worth: two Vaulthalla versions' definitions merged into one, or a call reaching a node that defines the tool otherwise.
    @Test func differingDefinitionsBecomeVariants() async throws {
        defer { registry.remove() }
        var older = Catalog.vhRun
        if case .object(var object) = older {
            object["description"] = "Runs a vh command (older catalog)."
            object["annotations"] = Catalog.annotations("write", title: "Run a vh command")
            older = .object(object)
        }
        let olderRun = older
        beta.set { $0.tools = [Catalog.vhRead, olderRun] }
        let client = try client()
        let tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vh_run_v2", "vaults_delete"])

        let primary = try #require(tools.first { $0["name"] == "vh_run" })
        let variant = try #require(tools.first { $0["name"] == "vh_run_v2" })
        // Each variant keeps its own node's annotations: nothing is merged.
        #expect(primary["annotations"] == Catalog.vhRun["annotations"])
        #expect(variant["annotations"] == olderRun["annotations"])
        #expect(primary["description"]?.stringValue?.contains("use vh_run_v2") == true)
        #expect(variant["description"]?.stringValue?.contains("Beta") == true)

        // A variant only reaches the nodes that define it that way.
        let wrong = try await client.call("vh_run", ["node": "Beta", "command": "status"])
        #expect(wrong["result"]?["isError"] == true)
        #expect(wrong["result"]?.text.contains("call vh_run_v2") == true)
        let right = try await client.call("vh_run_v2", ["node": "Beta", "command": "status"])
        #expect(right["result"]?.text == "beta ran vh_run")
        #expect(beta.calls.map(\.name) == ["vh_run"])
        #expect(alpha.calls.isEmpty)
    }

    /// Worth: a call routed to the wrong node, forwarding the node argument, or without the negotiated version.
    @Test func callsRouteToTheNamedNodeWithoutTheNodeArgument() async throws {
        defer { registry.remove() }
        let client = try client()
        _ = try await client.tools()

        let byName = try await client.call("vh_read", ["node": "beta", "command": "vault list"])
        #expect(byName["result"] == ["content": [["type": "text", "text": "beta ran vh_read"]], "isError": false])
        let byID = try await client.call("vh_read", ["node": "node-a", "command": "status"])
        #expect(byID["result"]?.text == "alpha ran vh_read")

        #expect(beta.calls.count == 1)
        #expect(beta.calls.first?.arguments == ["command": "vault list"])
        #expect(alpha.calls.first?.arguments == ["command": "status"])
        // Every request after initialize carried the negotiated version.
        let headers = beta.headers
        #expect(beta.methods.first == "initialize" && headers.first == .some(nil))
        #expect(headers.dropFirst().allSatisfy { $0 == "2025-11-25" })
        #expect(beta.methods.filter { $0 == "initialize" }.count == 1)
    }

    /// Worth: the bridge stripping, faking or swallowing the node's destructive-confirmation gate.
    @Test func needsConfirmationAndConfirmPassThrough() async throws {
        defer { registry.remove() }
        let client = try client()
        _ = try await client.tools()

        let refused = try await client.call("vaults_delete", ["node": "Alpha", "name": "projects"])
        #expect(refused["result"] == FakeDaemon.needsConfirmation(tool: "vaults_delete"))
        #expect(refused["result"]?["structuredContent"]?["needs_confirmation"] == "destructive")

        let confirmed = try await client.call("vaults_delete", [
            "node": "Alpha", "name": "projects", "confirm": ["destructive": true],
        ])
        #expect(confirmed["result"]?["isError"] == false)
        #expect(alpha.calls.last?.arguments == ["name": "projects", "confirm": ["destructive": true]])
    }

    /// Worth: a node's JSON-RPC error rewritten instead of passed back as it came.
    @Test func nodeProtocolErrorsPassThroughVerbatim() async throws {
        defer { registry.remove() }
        let client = try client()
        _ = try await client.tools()
        // The node dropped the tool since the list was fetched: its JSON-RPC error comes back as it was.
        alpha.set { $0.tools = [Catalog.vhRead] }
        let reply = try await client.call("vh_run", ["node": "Alpha", "command": "status"])
        #expect(reply["error"] == ["code": -32602, "message": "Unknown tool: vh_run"])
    }

    /// Worth: a call with a missing, unknown or ambiguous node, or an unknown tool, reaching a node anyway.
    @Test func badNodeArgumentsAndUnknownTools() async throws {
        defer { registry.remove() }
        try registry.writer.add(TempRegistry.paired("node-c", name: "alpha"))
        let client = try client()
        _ = try await client.tools()

        let missing = try await client.call("vh_read", ["command": "status"])
        #expect(missing["result"]?["isError"] == true)
        #expect(missing["result"]?.text.contains("node argument") == true)
        let unknown = try await client.call("vh_read", ["node": "gamma", "command": "status"])
        #expect(unknown["result"]?.text.contains("No node gamma") == true)
        let ambiguous = try await client.call("vh_read", ["node": "ALPHA", "command": "status"])
        #expect(ambiguous["result"]?.text.contains("Several nodes") == true)
        let tool = try await client.call("vh_teleport", ["node": "Alpha"])
        #expect(tool["error"]?["code"] == -32602)
        let notObject = try await client.request("tools/call", ["name": "vh_read", "arguments": "x"])
        #expect(notObject["error"]?["code"] == -32602)
        #expect(alpha.calls.isEmpty && beta.calls.isEmpty)
    }

    /// Worth: a key or secret export/import command line reaching a node.
    @Test func keyCommandsNeverLeaveTheBridge() async throws {
        defer { registry.remove() }
        let client = try client()
        _ = try await client.tools()
        for command in ["vault keys export projects", "vault key import projects --file k.json",
                        "secrets export", "VAULT KEYS EXPORT 3"] {
            let reply = try await client.call("vh_run", ["node": "Alpha", "command": .string(command)])
            #expect(reply["result"]?["isError"] == true)
            #expect(reply["result"]?.text.contains("never handled through MCP") == true)
        }
        let status = try await client.call("vh_read", ["node": "Alpha", "command": "vault keys status"])
        #expect(status["result"]?["isError"] == false)
        #expect(alpha.calls.map(\.name) == ["vh_read"])

        #expect(ToolCatalog.isKeyMaterial(toolName: "vault_keys_export"))
        #expect(ToolCatalog.isKeyMaterial(toolName: "secrets_update"))
        #expect(!ToolCatalog.isKeyMaterial(toolName: "vault_keys_status"))
        #expect(!ToolCatalog.isKeyMaterial(toolName: "users_create"))
    }

    /// Linking servers is decided by a person in the app (the server's design/peers/link.md, "Who may link servers"):
    /// no tool about it is listed, whatever a node offers, and no command line reaches `vh peer` on a node.
    /// Worth: a server-linking tool listed or a `vh peer` command line reaching a node.
    @Test func serverLinkingNeverReachesANode() async throws {
        defer { registry.remove() }
        let peerTools: [JSONValue] = ["peer_list", "peer_link_start", "peers_pairing_approve", "peer_unlink"].map {
            ["name": .string($0), "description": "Linked servers.", "inputSchema": ["type": "object"],
             "annotations": Catalog.annotations("write", title: $0)]
        }
        alpha.set { $0.tools = Catalog.standard + peerTools }
        let client = try client()
        try await client.initialize()
        let tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vaults_delete"])

        for command in ["peer link 10.0.0.2:36972", "peer approve abc --code 123456", "vh peer pair", "PEER LIST",
                        "peers list", "\"peer\" unlink 1", "peer.link.start"] {
            for tool in ["vh_run", "vh_read"] {
                let reply = try await client.call(tool, ["node": "Alpha", "command": .string(command)])
                #expect(reply["result"]?["isError"] == true, "\(tool) \(command)")
                #expect(reply["result"]?.text.contains("decided by a person") == true)
            }
        }
        let call = try await client.call("peer_list", ["node": "Alpha"])
        #expect(call["error"]?["code"] == -32602)
        #expect(alpha.calls.isEmpty)

        // Commands that merely mention the word still run.
        let other = try await client.call("vh_read", ["node": "Alpha", "command": "device list --peer"])
        #expect(other["result"]?["isError"] == false)
        #expect(ToolCatalog.isServerLinking(toolName: "peer_pairing_open"))
        #expect(!ToolCatalog.isServerLinking(toolName: "peering_status") && !ToolCatalog.isServerLinking(toolName: "users_create"))
        #expect(!ToolCatalog.isServerLinking(commandLine: "vault list") && !ToolCatalog.isServerLinking(commandLine: ""))
    }

    /// Pairing a device gives it an account, decided by a person comparing the codes (issue #96): no tool that pairs,
    /// lists or settles pairing requests is listed, whatever a node offers, and no command line reaches `vh device
    /// pair`, `pending`, `approve` or `deny` on a node. Listing devices still works.
    /// Worth: a device-pairing tool listed or a pairing command line reaching a node.
    @Test func devicePairingNeverReachesANode() async throws {
        defer { registry.remove() }
        let pairingTools: [JSONValue] = ["device_pair", "device_pairing_open", "devices_pairing_approve", "device_approve",
                                         "device_deny", "device_pending", "device_approval_submit",
                                         "device_approval_key_replace", "devices_pairing_open_for_user"].map {
            ["name": .string($0), "description": "Device pairing.", "inputSchema": ["type": "object"],
             "annotations": Catalog.annotations("write", title: $0)]
        }
        alpha.set { $0.tools = Catalog.standard + pairingTools }
        let client = try client()
        try await client.initialize()
        let tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vaults_delete"])

        for command in ["device pair", "vh device pair --json", "device pending", "device requests",
                        "device approve req-1 --code 123456", "DEVICE DENY req-1", "devices approve req-1",
                        "\"device\" pair", "device.pairing.approve", "device.pair.request", "device.approval.submit",
                        "device.approval.key.replace", "DEVICE.APPROVAL.KEY.REPLACE {\"public_key_spki_b64\": \"x\"}",
                        "device.pairing.open {\"user_id\": 5}", "vh device pair --user alice"] {
            for tool in ["vh_run", "vh_read"] {
                let reply = try await client.call(tool, ["node": "Alpha", "command": .string(command)])
                #expect(reply["result"]?["isError"] == true, "\(tool) \(command)")
                #expect(reply["result"]?.text.contains("decided by a person") == true)
            }
        }
        let call = try await client.call("device_pairing_open", ["node": "Alpha"])
        #expect(call["error"]?["code"] == -32602)
        #expect(alpha.calls.isEmpty)

        let list = try await client.call("vh_read", ["node": "Alpha", "command": "device list"])
        #expect(list["result"]?["isError"] == false)
        #expect(!ToolCatalog.isDevicePairing(toolName: "devices_list") && !ToolCatalog.isDevicePairing(toolName: "repair_index"))
        #expect(!ToolCatalog.isDevicePairing(commandLine: "device list") && !ToolCatalog.isDevicePairing(commandLine: ""))
        #expect(!ToolCatalog.isDevicePairing(commandLine: "device rename 3 laptop"))
    }

    /// Whether a health finding has been dealt with is decided by a person (the server's design/health/findings.md
    /// §7): no tool that acknowledges or silences one is listed, and no command line doing it reaches a node.
    /// Reading findings still works.
    /// Worth: a tool or command that acknowledges or silences a health finding reaching a node.
    @Test func findingStateNeverReachesANode() async throws {
        defer { registry.remove() }
        let stateTools: [JSONValue] = ["health_ack", "health_silence", "health_unsilence", "health_finding_acknowledge"]
            .map {
                ["name": .string($0), "description": "Health findings.", "inputSchema": ["type": "object"],
                 "annotations": Catalog.annotations("write", title: $0)]
            }
        alpha.set { $0.tools = Catalog.standard + stateTools }
        let client = try client()
        try await client.initialize()
        let tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vaults_delete"])

        for command in ["health ack system.db.warning", "vh health silence system.db.warning --for 24h",
                        "HEALTH UNSILENCE system.db.warning", "health.finding.acknowledge"] {
            for tool in ["vh_run", "vh_read"] {
                let reply = try await client.call(tool, ["node": "Alpha", "command": .string(command)])
                #expect(reply["result"]?["isError"] == true, "\(tool) \(command)")
                #expect(reply["result"]?.text.contains("decided by a person") == true)
            }
        }
        #expect(alpha.calls.isEmpty)
        let list = try await client.call("vh_read", ["node": "Alpha", "command": "health"])
        #expect(list["result"]?["isError"] == false)
        #expect(!ToolCatalog.isFindingState(toolName: "health_list") && !ToolCatalog.isFindingState(toolName: "status"))
        #expect(!ToolCatalog.isFindingState(commandLine: "health.findings.list"))
    }

    /// Mirrored vaults are a person's decision (switch, take over, detach, end, remove a copy): no tool about them is
    /// listed, whatever a node offers, and no command line reaches `vh mirror` on a node.
    /// Worth: a mirrored-vault tool listed or a `vh mirror` command line reaching a node.
    @Test func mirroredVaultsNeverReachANode() async throws {
        defer { registry.remove() }
        let mirrorTools: [JSONValue] = ["mirror_list", "mirror_switch", "mirrors_takeover", "mirror_detach_copy"].map {
            ["name": .string($0), "description": "Mirrored vaults.", "inputSchema": ["type": "object"],
             "annotations": Catalog.annotations("write", title: $0)]
        }
        alpha.set { $0.tools = Catalog.standard + mirrorTools }
        let client = try client()
        try await client.initialize()
        let tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vaults_delete"])

        for command in ["mirror switch 4", "mirror takeover 4 --confirm Photos", "vh mirror detach 4", "MIRROR LIST",
                        "mirrors list", "\"mirror\" cancel 4 --remove-copy", "mirror.detach.copy", "mirror versions 4",
                        "mirror relink 4 --with vps", "mirror relink 4 --approve --confirm Photos", "mirror.relink.accept",
                        "mirror opaque list", "mirror opaque end 4 --remove-copy", "mirror.opaque.offer"] {
            for tool in ["vh_run", "vh_read"] {
                let reply = try await client.call(tool, ["node": "Alpha", "command": .string(command)])
                #expect(reply["result"]?["isError"] == true, "\(tool) \(command)")
                #expect(reply["result"]?.text.contains("decided by a person") == true)
            }
        }
        let call = try await client.call("mirror_switch", ["node": "Alpha"])
        #expect(call["error"]?["code"] == -32602)
        #expect(alpha.calls.isEmpty)

        // Commands that merely mention the word still run (a sync policy named mirror, say).
        let other = try await client.call("vh_read", ["node": "Alpha", "command": "vault sync show 3 --mode mirror"])
        #expect(other["result"]?["isError"] == false)
        #expect(ToolCatalog.isMirroring(toolName: "mirror_held_retry"))
        #expect(ToolCatalog.isMirroring(toolName: "mirror_opaque_list") && ToolCatalog.isMirroring(toolName: "mirror_opaque_end"))
        #expect(!ToolCatalog.isMirroring(toolName: "mirroring_status") && !ToolCatalog.isMirroring(toolName: "vaults_create"))
        #expect(!ToolCatalog.isMirroring(commandLine: "vault list") && !ToolCatalog.isMirroring(commandLine: ""))
    }

    /// Lockboxes carry credentials an outside person sealed for their opener: agents never touch them (the server's
    /// design/core/lockbox.md, security property 7). No lockbox tool is listed, reads included, and no command line
    /// reaches `vh lockbox` or a `lockbox.*` command on a node.
    /// Worth: a lockbox tool listed (reads included) or a lockbox command line reaching a node.
    @Test func lockboxesNeverReachANode() async throws {
        defer { registry.remove() }
        let lockboxTools: [JSONValue] = ["lockbox_list", "lockbox_get", "lockbox_collect", "lockboxes_purge",
                                         "lockbox_public_open"].map {
            ["name": .string($0), "description": "Lockboxes.", "inputSchema": ["type": "object"],
             "annotations": Catalog.annotations("read", title: $0)]
        }
        alpha.set { $0.tools = Catalog.standard + lockboxTools }
        let client = try client()
        try await client.initialize()
        let tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vaults_delete"])

        for command in ["lockbox list", "vh lockbox collect 0f8e7c6a", "LOCKBOX GET 1", "lockboxes list",
                        "\"lockbox\" purge 1", "lockbox.collect", "lockbox.list", "lockbox.public.submit"] {
            for tool in ["vh_run", "vh_read"] {
                let reply = try await client.call(tool, ["node": "Alpha", "command": .string(command)])
                #expect(reply["result"]?["isError"] == true, "\(tool) \(command)")
                #expect(reply["result"]?.text.contains("never handled through MCP") == true)
            }
        }
        let call = try await client.call("lockbox_list", ["node": "Alpha"])
        #expect(call["error"]?["code"] == -32602)
        #expect(alpha.calls.isEmpty)

        // Commands that merely mention the word elsewhere still run.
        let other = try await client.call("vh_read", ["node": "Alpha", "command": "vault list --name lockbox"])
        #expect(other["result"]?["isError"] == false)
        #expect(ToolCatalog.isLockbox(toolName: "lockbox_revoke") && ToolCatalog.isLockbox(toolName: "Lockboxes-List"))
        #expect(!ToolCatalog.isLockbox(toolName: "lockboxing") && !ToolCatalog.isLockbox(toolName: "vaults_create"))
        #expect(!ToolCatalog.isLockbox(commandLine: "vault list") && !ToolCatalog.isLockbox(commandLine: ""))
        #expect(!ToolCatalog.isListable(["name": "lockbox_list", "inputSchema": ["type": "object"]]))
    }

    /// Worth: a cancelled call left running on the node connection, still answered, or blocking other requests.
    @Test func cancellationStopsTheRequestAndSuppressesTheAnswer() async throws {
        defer { registry.remove() }
        let client = try client()
        _ = try await client.tools()
        alpha.set { $0.holdCalls = true }

        await client.send(["jsonrpc": "2.0", "id": "slow", "method": "tools/call",
                           "params": ["name": "vh_read", "arguments": ["node": "Alpha", "command": "status"]]])
        try await alpha.changes.wait("the call reaches the node") { [alpha] in alpha.callsStarted == 1 }
        // Other requests are answered while the call runs.
        #expect(try await client.request("ping")["result"] == [:])

        await client.send(["jsonrpc": "2.0", "method": "notifications/cancelled",
                           "params": ["requestId": "slow", "reason": "user"]])
        try await SafetyNet.wait("the cancelled call ends") { await client.bridge.drain() }
        #expect(alpha.cancelledCalls == 1)
        #expect(client.answer(to: "slow") == nil)
        #expect(alpha.calls.isEmpty)
    }

    /// Worth: a call outliving its deadline (or cut short before it), or a slow command marking its node offline.
    @Test func aCallPastItsDeadlineIsAbandoned() async throws {
        defer { registry.remove() }
        let clock = ManualClock()
        let client = try client(settings: Client.settings(deadline: .seconds(200), clock: clock))
        _ = try await client.tools()
        alpha.set { $0.holdCalls = true }

        await client.send(["jsonrpc": "2.0", "id": "slow", "method": "tools/call",
                           "params": ["name": "vh_read", "arguments": ["node": "Alpha", "command": "status"]]])
        try await alpha.changes.wait("the call reaches the node") { [alpha] in alpha.callsStarted == 1 }
        try await clock.waitForSleepers(1, "the call's deadline runs")
        clock.advance(by: .seconds(199))
        #expect(client.answer(to: "slow") == nil, "not abandoned before its deadline")
        #expect(alpha.cancelledCalls == 0)

        clock.advance(by: .seconds(1))
        let reply = try await client.answer(waitingFor: "slow")
        #expect(reply["result"]?["isError"] == true)
        #expect(reply["result"]?.text.contains("didn't finish within 200 s") == true)
        #expect(alpha.cancelledCalls == 1)
        // A slow command doesn't make the node offline.
        #expect(JSONValue.array(try await client.tools()).toolNames.contains("vh_read"))
    }

    /// Worth: a node that changed MCP versions mid-session failing calls instead of re-initializing once.
    @Test func aProtocolRefusalReinitializes() async throws {
        defer { registry.remove() }
        let client = try client()
        _ = try await client.tools()
        // The node was upgraded or downgraded meanwhile and refuses the negotiated version.
        alpha.set { $0.versions = ["2025-06-18"] }
        let reply = try await client.call("vh_read", ["node": "Alpha", "command": "status"])
        #expect(reply["result"]?.text == "alpha ran vh_read")
        #expect(alpha.methods.suffix(4) == ["tools/call", "initialize", "notifications/initialized", "tools/call"])
        #expect(alpha.headers.last == "2025-06-18")
    }

    /// Worth: an offline node's tools still listed, or the client never told as nodes go and come back.
    @Test func offlineNodesLoseTheirToolsAndTheClientIsTold() async throws {
        defer { registry.remove() }
        beta.set { $0.online = false }
        let clock = ManualClock()
        let client = try client(settings: Client.settings(poll: .seconds(60), clock: clock))
        try await client.initialize()

        var tools = try await client.tools()
        let nodeHelp = tools.first { $0["name"] == "vh_read" }?["inputSchema"]?["properties"]?["node"]?["description"]
        #expect(nodeHelp?.stringValue?.contains("Beta") == false)

        let offline = try await client.call("vh_read", ["node": "Beta", "command": "status"])
        #expect(offline["result"]?["isError"] == true)
        #expect(offline["result"]?.text.contains("Beta is offline") == true)

        let rows = try await client.nodeRows()
        #expect(rows.map { $0["reachable"] } == [true, false])
        #expect(rows.map { $0["pairing"] } == ["paired", "paired"])
        #expect(rows[1]["problem"]?.stringValue?.isEmpty == false)

        // Everything goes offline: the next poll finds it, the list changes, and the client hears about it.
        alpha.set { $0.online = false }
        try await clock.waitForSleepers(1, "the poll waits for its interval")
        #expect(client.listChangedCount == 0)
        clock.advance(by: .seconds(60))
        try await client.wait("a list change after the poll", for: Client.isListChanged)
        tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list"])

        // A node coming back brings its tools back at the next poll.
        let before = client.listChangedCount
        beta.set { $0.online = true }
        try await clock.waitForSleepers(1, "the next poll waits for its interval")
        clock.advance(by: .seconds(60))
        try await client.wait("another list change", count: before + 1, for: Client.isListChanged)
        #expect(client.listChangedCount == before + 1)
        tools = try await client.tools()
        #expect(JSONValue.array(tools).toolNames == ["nodes_list", "vh_read", "vh_run", "vaults_delete"])
        await client.bridge.shutdown()
    }

    /// Worth: a 404 from /mcp explained wrongly for what the node announced for device.mcp.
    @Test(arguments: [
        (ProtocolSupport?.none, "without remote MCP"),
        (.some(.unknown), "without remote MCP"),
        (.some(.no), "Update Vaulthalla on the node"),
        (.some(.yes), "although its Vaulthalla serves remote MCP"),
    ])
    func aMissingEndpointIsReadAgainstTheNodesCapabilities(announced: ProtocolSupport?, words: String) async throws {
        defer { registry.remove() }
        alpha.set { $0.missingEndpoint = true }
        let node = Node(id: NodeID(rawValue: "node-a"), displayName: "Alpha",
                        endpoint: NodeEndpoint(host: "alpha.local", port: 36982),
                        pairing: .paired(serverSPKISHA256: Data(repeating: 1, count: 32), deviceID: "d", since: .now))
        let remote = RemoteNode(node: node, connector: FakeConnector(daemons: [node.id: alpha], mcp: announced),
                                idleTimeout: .seconds(5), clientVersion: "test")
        #expect(await remote.refreshTools(timeout: .seconds(5)) == false)
        let problem = try #require(await remote.problem)
        #expect(problem.contains(words), "\(problem)")
    }

    /// Worth: an unpaired node offering tools, or missing from nodes_list.
    @Test func unpairedNodesAreListedButOfferNothing() async throws {
        defer { registry.remove() }
        try registry.writer.add(Node(id: NodeID(rawValue: "node-p"), displayName: "Pending",
                                    endpoint: NodeEndpoint(host: "10.0.0.9"), pairing: .pending(code: "123456")))
        let client = try client()
        let listed = try await client.call("nodes_list", [:])
        let rows = try #require(listed["result"]?["structuredContent"]?["nodes"]?.arrayValue)
        #expect(rows.map { $0["name"] } == ["Pending", "Alpha", "Beta"])
        #expect(rows[0]["pairing"] == "pending" && rows[0]["reachable"] == .null)
        #expect(rows[0]["host"] == "10.0.0.9" && rows[0]["port"] == 36972)
        let call = try await client.call("vh_read", ["node": "Pending", "command": "status"])
        #expect(call["result"]?.text.contains("isn't paired") == true)
    }

    /// Worth: VAULTHALLA_MCP_TIMEOUT misread (0 must mean no limit, junk must keep the default).
    @Test func deadlineEnvironment() {
        var settings = MCPBridge.Settings()
        #expect(settings.callDeadline == .seconds(600))
        var applied = settings.apply(environment: ["VAULTHALLA_MCP_TIMEOUT": "90"])
        #expect(applied && settings.callDeadline == .seconds(90))
        applied = settings.apply(environment: ["VAULTHALLA_MCP_TIMEOUT": "0"])
        #expect(applied && settings.callDeadline == nil)
        applied = settings.apply(environment: ["VAULTHALLA_MCP_TIMEOUT": "soon"])
        #expect(!applied && settings.callDeadline == nil)
    }
}
