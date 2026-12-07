import Foundation
import Testing
import VHCore
@testable import VHAgents

/// Claude Code and Codex through an in-memory fake of their CLIs (``FakeCLIs``) and a temporary HOME: detection, add
/// (and repair), remove, and the typed states for a missing, too old, slow or unexpected CLI. Nothing is spawned; the
/// real CLIs and the real configuration are never used (LiveAgentCLITests, opt-in, runs the real ones).
@Suite struct ClaudeCodeTests {
    let stubs: StubHome
    let claude: ClaudeCodeIntegration

    init() throws {
        stubs = try StubHome()
        var claude = ClaudeCodeIntegration(environment: stubs.environment)
        // Distinct values, so each call can be checked for the deadline it was given.
        claude.getTimeout = .seconds(45)
        claude.changeTimeout = .seconds(30)
        claude.versionTimeout = .seconds(10)
        self.claude = claude
    }

    var clis: FakeCLIs { stubs.clis }

    /// Worth: a missing `claude` reported as anything but not installed (or an add attempted without it).
    @Test func missingCLIIsNotInstalled() async throws {
        defer { stubs.remove() }
        try FileManager.default.removeItem(at: stubs.bin.appending(path: "claude"))
        #expect(await claude.status(bridge: stubs.bridge) == .notInstalled)
        #expect(await claude.add(bridge: stubs.bridge) == .failed("Claude Code isn't installed."))
        #expect(clis.calls.isEmpty)
    }

    /// Worth: the exact `claude mcp add-json --scope user` argument vector and JSON (the bridge path as one argument,
    /// untouched), verification after adding, idempotence, and the tools running in the empty working directory.
    @Test func addsWithAnArgumentArrayAndVerifies() async throws {
        defer { stubs.remove() }
        let before = await claude.status(bridge: stubs.bridge)
        guard case .installed(let found, let report) = before else { Issue.record("\(before)"); return }
        #expect(found.version == "2.1.318 (Claude Code)")
        #expect(found.discovery == .loginShellPath)
        #expect(found.url == stubs.bin.appending(path: "claude"))
        #expect(report.registration == .notAdded)

        #expect(await claude.add(bridge: stubs.bridge) == .done)
        let after = await claude.status(bridge: stubs.bridge)
        #expect(after.registration == .current)
        if case .installed(_, let report) = after { #expect(report.health == "Connected") }

        // The path with quotes, spaces and shell syntax reached the CLI as one JSON argument, untouched.
        let add = try #require(clis.subcommands("claude").first { $0.starts(with: ["mcp", "add-json"]) })
        #expect(add.count == 6)
        #expect(Array(add.prefix(5)) == ["mcp", "add-json", "--scope", "user", "vaulthalla-desktop"])
        let json = try #require(try JSONSerialization.jsonObject(with: Data(add[5].utf8)) as? [String: Any])
        #expect(json["command"] as? String == stubs.bridge.path)
        #expect(json["args"] as? [String] == ["--client", "claude-code"])
        #expect(json["type"] as? String == "stdio")

        // Every call ran in the empty working directory with the environment's variables and the right deadline.
        let environment = stubs.environment
        for call in clis.calls {
            #expect(call.directory == environment.workingDirectory)
            #expect(call.environment == environment.processEnvironment)
            let expected: Duration = switch call.arguments.dropFirst().first {
            case nil: claude.versionTimeout
            case "get": claude.getTimeout
            default: claude.changeTimeout
            }
            #expect(call.timeout == expected, "\(call.arguments)")
        }

        // Adding again changes nothing.
        let count = clis.subcommands("claude").count
        #expect(await claude.add(bridge: stubs.bridge) == .done)
        #expect(clis.subcommands("claude").dropFirst(count).allSatisfy { $0.starts(with: ["mcp", "get"]) })
    }

    /// Worth: a registration pointing at a moved app, or one added by hand without `--client`, must be replaced
    /// (remove, then add), since `claude mcp add-json` refuses to overwrite.
    @Test func repairsAStaleOrHandMadeRegistration() async throws {
        defer { stubs.remove() }
        clis.claudeRegistration =
            #"{"type":"stdio","command":"/Volumes/Vaulthalla/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp","args":[]}"#
        #expect(await claude.status(bridge: stubs.bridge).registration
            == .stale(registered: "/Volumes/Vaulthalla/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp"))

        let handMade = try JSONSerialization.data(withJSONObject: ["type": "stdio", "command": stubs.bridge.path,
                                                                   "args": [String]()])
        clis.claudeRegistration = String(decoding: handMade, as: UTF8.self)
        #expect(await claude.status(bridge: stubs.bridge).registration == .handMade)

        #expect(await claude.add(bridge: stubs.bridge) == .done)
        #expect(await claude.status(bridge: stubs.bridge).registration == .current)
        let changes = clis.subcommands("claude").filter { $0.count > 1 && $0[1] != "get" }.map { Array($0.prefix(4)) }
        #expect(changes == [["mcp", "remove", "--scope", "user"], ["mcp", "add-json", "--scope", "user"]])
    }

    /// Worth: remove touching anything but the user scope, or hiding that there was nothing to remove.
    @Test func removesFromTheUserScopeOnly() async throws {
        defer { stubs.remove() }
        #expect(await claude.add(bridge: stubs.bridge) == .done)
        #expect(await claude.remove(bridge: stubs.bridge) == .done)
        #expect(await claude.status(bridge: stubs.bridge).registration == .notAdded)
        #expect(clis.subcommands("claude").last == ["mcp", "get", "vaulthalla-desktop"])
        #expect(clis.subcommands("claude").contains(["mcp", "remove", "--scope", "user", "vaulthalla-desktop"]))
        // Removing what isn't there is reported, not hidden.
        guard case .failed(let why) = await claude.remove(bridge: stubs.bridge) else { Issue.record(); return }
        #expect(why.contains("No user-scoped MCP server"))
    }

    /// Worth: an old CLI, an unknown answer or one that never answers must each be a typed state, never a change
    /// and never a wait past the configured deadline.
    @Test func oldUnexpectedAndSlowCLIsAreTypedStates() async throws {
        defer { stubs.remove() }
        clis.setMode("claude", .old)
        guard case .unsupported = await claude.status(bridge: stubs.bridge) else { Issue.record("old"); return }
        guard case .failed = await claude.add(bridge: stubs.bridge) else { Issue.record("old add"); return }
        #expect(!clis.subcommands("claude").contains { $0.count > 1 && $0[1] == "add-json" })

        clis.setMode("claude", .garbage)
        guard case .unsupported = await claude.status(bridge: stubs.bridge) else { Issue.record("garbage"); return }

        // A CLI that never answers: the runner's deadline passes (the fake answers as the real runner does then).
        clis.setMode("claude", .hang)
        let before = clis.calls.count
        guard case .failed(let found, let detail) = await claude.status(bridge: stubs.bridge) else {
            Issue.record("hang"); return
        }
        #expect(detail.contains("in time"))
        #expect(found.version == nil, "a version that never came is not made up")
        let calls = clis.calls.dropFirst(before)
        #expect(calls.map(\.arguments) == [["--version"], ["mcp", "get", "vaulthalla-desktop"]])
        #expect(calls.map(\.timeout) == [claude.versionTimeout, claude.getTimeout])
        guard case .failed(let why) = await claude.add(bridge: stubs.bridge) else { Issue.record("hang add"); return }
        #expect(why.contains("in time"))
        #expect(!clis.subcommands("claude").contains { $0.count > 1 && $0[1] == "add-json" })
    }

    /// Worth: Claude Code's `mcp get` text form misread (scope, health, command with spaces, arguments, non-stdio).
    @Test func parsesTheGetOutput() {
        let text = """
            vaulthalla-desktop:
              Scope: Local config (private to you in this project)
              Status: ✘ Failed to connect
              Issue: ENOENT
              Type: stdio
              Command: /Applications/My Apps/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp
              Args: --client claude-code
              Environment:
            """
        let entry = ClaudeCodeIntegration.parseGet(text)
        #expect(entry == .init(scope: "Local config (private to you in this project)", health: "Failed to connect",
                               command: "/Applications/My Apps/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp",
                               arguments: ["--client", "claude-code"]))
        #expect(ClaudeCodeIntegration.parseGet("vaulthalla-desktop:\n  Type: http\n") == nil)
    }
}

@Suite struct CodexTests {
    let stubs: StubHome
    let codex: CodexIntegration

    init() throws {
        stubs = try StubHome()
        var codex = CodexIntegration(environment: stubs.environment)
        codex.locateDesktopCLI = { _ in nil }
        codex.timeout = .seconds(30)
        codex.versionTimeout = .seconds(10)
        self.codex = codex
    }

    var clis: FakeCLIs { stubs.clis }

    static let prefix = "# my settings\nmodel = \"x\"\r\n\n[mcp_servers.other]\ncommand = \"true\"\ntool_timeout_sec = 5\n\n"
    static let suffix = "\n[profiles.fast]\nmodel = \"y\"  # trailing\n"

    @Test func installsUsingTheChatGPTBundleWithoutAStandaloneCLI() async throws {
        defer { stubs.remove() }
        try FileManager.default.removeItem(at: stubs.bin.appending(path: "codex"))
        let app = stubs.root.appending(path: "ChatGPT Test.app")
        let bundled = app.appending(path: "Contents/Resources/codex-cli/bin/codex")
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.openai.codex",
                                                                           "CFBundlePackageType": "APPL"],
                                                       format: .xml, options: 0)
        try plist.write(to: app.appending(path: "Contents/Info.plist"))
        try StubHome.write("#!/bin/sh\nexit 99\n", to: bundled)
        var integration = codex
        integration.locateDesktopCLI = { _ in CodexIntegration.bundledCLI(in: app) }

        #expect(await integration.add(bridge: stubs.bridge) == .done)
        let status = await integration.status(bridge: stubs.bridge)
        guard case .installed(let found, let report) = status else { Issue.record("\(status)"); return }
        #expect(BridgeCommand.samePath(found.url.path, bundled.path))
        #expect(found.discovery == .applicationRegistry)
        #expect(found.version == "codex-cli 0.171.0")
        #expect(report == .init(registration: .current, toolTimeout: 600))
        #expect(clis.subcommands("codex").contains(["mcp", "add", "vaulthalla-desktop", "--", stubs.bridge.path,
                                                    "--client", "codex"]))
    }

    @Test func aSavedButDisabledRegistrationIsNeverReportedAsActiveOrReplaced() async throws {
        defer { stubs.remove() }
        let data = try JSONSerialization.data(withJSONObject: ["enabled": false,
            "transport": ["command": stubs.bridge.path, "args": ["--client", "codex"]]])
        let original = String(decoding: data, as: UTF8.self)
        clis.codexRegistration = original

        #expect(await codex.status(bridge: stubs.bridge).registration == .disabled)
        guard case .manual(let instructions) = await codex.add(bridge: stubs.bridge) else {
            Issue.record("A disabled registration should explain how to enable it in Codex.")
            return
        }
        #expect(instructions.contains("MCP servers"))
        #expect(clis.codexRegistration == original)
        #expect(clis.subcommands("codex").allSatisfy { $0.starts(with: ["mcp", "get"]) })
    }

    @Test func theConfigPathUsesTheCLIsWorkingDirectoryForARelativeHome() {
        defer { stubs.remove() }
        var integration = codex
        integration.environment.processEnvironment["CODEX_HOME"] = "codex-home"
        #expect(integration.configURL == stubs.environment.workingDirectory.appending(path: "codex-home/config.toml"))
    }

    @Test func repairingOnlyTheTimeoutRetainsTheUsersToolPolicy() async throws {
        defer { stubs.remove() }
        let data = try JSONSerialization.data(withJSONObject: ["enabled": true, "tool_timeout_sec": 120,
            "transport": ["command": stubs.bridge.path, "args": ["--client", "codex"]]])
        let policy = "[mcp_servers.vaulthalla-desktop]\ntool_timeout_sec = 120\nenabled_tools = [\"nodes_list\"]\n"
        try policy.write(to: stubs.codexConfig, atomically: true, encoding: .utf8)
        clis.codexRegistration = String(decoding: data, as: UTF8.self)

        #expect(await codex.add(bridge: stubs.bridge) == .done)
        let saved = try String(contentsOf: stubs.codexConfig, encoding: .utf8)
        #expect(saved == policy.replacingOccurrences(of: "120", with: "600"))
        #expect(clis.subcommands("codex").allSatisfy { $0.starts(with: ["mcp", "get"]) })
    }

    /// Worth: the exact `codex mcp add` argument vector, the one-line `tool_timeout_sec` edit leaving every other
    /// byte (and no stray file) in config.toml, idempotence, and remove.
    @Test func addsSetsTheTimeoutAndChangesNothingElse() async throws {
        defer { stubs.remove() }
        clis.setCodexConfigAround(prefix: Self.prefix, suffix: Self.suffix)
        #expect(await codex.status(bridge: stubs.bridge).registration == .notAdded)
        #expect(await codex.add(bridge: stubs.bridge) == .done)

        let status = await codex.status(bridge: stubs.bridge)
        #expect(status == .installed(FoundApp(url: stubs.bin.appending(path: "codex"), discovery: .loginShellPath,
                                              version: "codex-cli 0.171.0"),
                                     .init(registration: .current, toolTimeout: 600)))
        let add = try #require(clis.subcommands("codex").first { $0.starts(with: ["mcp", "add"]) })
        #expect(add == ["mcp", "add", "vaulthalla-desktop", "--", stubs.bridge.path, "--client", "codex"])
        #expect(clis.calls.allSatisfy { $0.directory == stubs.environment.workingDirectory })
        #expect(clis.calls.allSatisfy { $0.timeout == ($0.arguments == ["--version"] ? codex.versionTimeout : codex.timeout) })

        let escaped = stubs.bridge.path.replacingOccurrences(of: "\"", with: "\\\"")
        let expected = Self.prefix + "[mcp_servers.vaulthalla-desktop]\ntool_timeout_sec = 600\ncommand = \"\(escaped)\"\n"
            + "args = [\"--client\", \"codex\"]\n" + Self.suffix
        #expect(try String(contentsOf: stubs.codexConfig, encoding: .utf8) == expected)
        // No backup or temporary file beside it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: stubs.codexConfig.deletingLastPathComponent().path)
            == ["config.toml"])

        // Again: nothing to do.
        let count = clis.subcommands("codex").count
        #expect(await codex.add(bridge: stubs.bridge) == .done)
        #expect(clis.subcommands("codex").dropFirst(count).allSatisfy { $0.starts(with: ["mcp", "get"]) })

        #expect(await codex.remove(bridge: stubs.bridge) == .done)
        #expect(clis.subcommands("codex").contains(["mcp", "remove", "vaulthalla-desktop"]))
        #expect(await codex.status(bridge: stubs.bridge).registration == .notAdded)
    }

    /// Worth: a registration pointing at a moved app must be re-added, not reported as current.
    @Test func staleAndHandMadeRegistrationsAreReplaced() async throws {
        defer { stubs.remove() }
        clis.codexRegistration =
            #"{"name":"vaulthalla-desktop","transport":{"type":"stdio","command":"/old/vaulthalla-mcp","args":[]},"tool_timeout_sec":null}"#
        #expect(await codex.status(bridge: stubs.bridge).registration == .stale(registered: "/old/vaulthalla-mcp"))
        #expect(await codex.add(bridge: stubs.bridge) == .done)
        #expect(await codex.status(bridge: stubs.bridge).registration == .current)
    }

    /// Worth: when the timeout edit isn't safe, the add still succeeds, the file is left alone, and the person is told
    /// how to set the timeout themselves.
    @Test func aConfigThatCantBeEditedSafelyKeepsTheDefaultAndSaysSo() async throws {
        defer { stubs.remove() }
        // A second table of the same name (invalid, but ours to leave alone): the edit is refused.
        clis.setCodexConfigAround(prefix: "", suffix: "[mcp_servers.vaulthalla-desktop]\ncommand = \"a\"\n\n")
        guard case .doneWithNote(let note) = await codex.add(bridge: stubs.bridge) else { Issue.record(); return }
        #expect(note.contains("60 seconds") && note.contains("tool_timeout_sec = 600"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: stubs.codexConfig.deletingLastPathComponent().path)
            == ["config.toml"])
    }

    /// Worth: an old CLI, an unknown answer or one that never answers must each be a typed state and never an add.
    @Test func oldUnexpectedAndSlowCLIsAreTypedStates() async throws {
        defer { stubs.remove() }
        clis.setMode("codex", .old)
        guard case .unsupported = await codex.status(bridge: stubs.bridge) else { Issue.record("old"); return }
        clis.setMode("codex", .garbage)
        guard case .unsupported = await codex.status(bridge: stubs.bridge) else { Issue.record("garbage"); return }
        guard case .failed = await codex.add(bridge: stubs.bridge) else { Issue.record("garbage add"); return }
        clis.setMode("codex", .hang)
        guard case .failed(_, let detail) = await codex.status(bridge: stubs.bridge) else { Issue.record("hang"); return }
        #expect(detail.contains("in time"))
        #expect(clis.calls.last?.timeout == codex.timeout)
        #expect(!clis.subcommands("codex").contains { $0.starts(with: ["mcp", "add"]) })
    }
}

@Suite struct CodexConfigEditTests {
    func edit(_ text: String) -> Result<String?, CodexConfigEdit.Refusal> {
        CodexConfigEdit.edit(text, seconds: 600, server: "vaulthalla-desktop")
    }

    /// Worth: the timeout edit changing any byte but its one line, or landing in the wrong table.
    @Test func insertsOrRewritesOneLine() throws {
        #expect(try edit("[mcp_servers.vaulthalla-desktop]\ncommand = \"a\"\n").get()
            == "[mcp_servers.vaulthalla-desktop]\ntool_timeout_sec = 600\ncommand = \"a\"\n")
        #expect(try edit("[mcp_servers.\"vaulthalla-desktop\"] # mine\r\ncommand = \"a\"\r\n").get()
            == "[mcp_servers.\"vaulthalla-desktop\"] # mine\r\ntool_timeout_sec = 600\r\ncommand = \"a\"\r\n")
        #expect(try edit("[mcp_servers.vaulthalla-desktop]\n  tool_timeout_sec=60\n[x]\ntool_timeout_sec = 1\n").get()
            == "[mcp_servers.vaulthalla-desktop]\n  tool_timeout_sec = 600\n[x]\ntool_timeout_sec = 1\n")
        #expect(try edit("[mcp_servers.vaulthalla-desktop]\ntool_timeout_sec = 600\n").get() == nil)
        // The server's env subtable is another table: the line goes in the server's own.
        #expect(try edit("[mcp_servers.vaulthalla-desktop.env]\nA = \"1\"\n[mcp_servers.vaulthalla-desktop]\n").get()
            == "[mcp_servers.vaulthalla-desktop.env]\nA = \"1\"\n[mcp_servers.vaulthalla-desktop]\ntool_timeout_sec = 600\n")
    }

    /// Worth: editing TOML shapes the narrow editor can't safely rewrite (inline tables, dotted keys, strings).
    @Test func refusesShapesItDoesntWrite() {
        // Inline table, dotted keys, a header inside a multi-line string, none at all.
        for text in ["[mcp_servers]\nvaulthalla-desktop = { command = \"a\" }\n",
                     "mcp_servers.vaulthalla-desktop.command = \"a\"\n",
                     "notes = \"\"\"\n[mcp_servers.vaulthalla-desktop]\n\"\"\"\n",
                     "notes = '''\n[mcp_servers.vaulthalla-desktop]\n",
                     ""] {
            guard case .failure = edit(text) else { Issue.record("edited: \(text)"); continue }
        }
    }

    /// Worth: replacing a symlinked config.toml with a plain file, widening its permissions, or leaving a temp file.
    @Test func writesThroughASymlinkAndKeepsPermissions() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "vh-codex-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appending(path: "dotfiles/config.toml")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appending(path: ".codex"), withIntermediateDirectories: true)
        try "[mcp_servers.vaulthalla-desktop]\ncommand = \"a\"\n".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: real.path)
        let link = directory.appending(path: ".codex/config.toml")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(CodexConfigEdit.setToolTimeout(600, server: "vaulthalla-desktop", in: link) == .changed)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
        #expect(try String(contentsOf: real, encoding: .utf8).contains("tool_timeout_sec = 600\n"))
        let mode = try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int
        #expect(mode == 0o640)
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.deletingLastPathComponent().path)
            == ["config.toml"])
        #expect(CodexConfigEdit.setToolTimeout(600, server: "vaulthalla-desktop", in: link) == .unchanged)
    }
}
