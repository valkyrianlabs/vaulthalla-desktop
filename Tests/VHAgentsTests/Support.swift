import Foundation
import Synchronization
@testable import VHAgents

/// Opt-in switch for the few tests whose whole worth is a real process boundary.
enum Integration {
    static let enabled = ProcessInfo.processInfo.environment["VH_INTEGRATION_TESTS"] == "1"
}

/// A temporary HOME with `claude` and `codex` placeholder executables on the search path (so ``AgentEnvironment``
/// locates them as it would the real CLIs; they are never run) and a bridge whose path has spaces, quotes and shell
/// syntax. The integrations run their tools through ``FakeCLIs``, which answers like the real CLIs do.
struct StubHome {
    let root: URL
    let home: URL
    let bin: URL
    /// The bridge registrations point at. The file is a script that prints its arguments, so the real `.mcpb`
    /// launcher can be run against it (integration-gated).
    let bridge: URL
    let clis: FakeCLIs

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "vh-agents-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = root.appending(path: "home", directoryHint: .isDirectory)
        bin = root.appending(path: "bin", directoryHint: .isDirectory)
        bridge = root.appending(path: #"Vault "halla" it's $(touch pwned); `x`.app/Contents/Helpers/vaulthalla-mcp"#)
        let manager = FileManager.default
        for directory in [home, bin, root.appending(path: "work"), bridge.deletingLastPathComponent(),
                          home.appending(path: ".codex")] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Self.write("#!/bin/sh\nexit 99\n", to: bin.appending(path: "claude"))
        try Self.write("#!/bin/sh\nexit 99\n", to: bin.appending(path: "codex"))
        try Self.write("#!/bin/sh\nfor a in \"$@\"; do printf '[%s]' \"$a\"; done\n", to: bridge)
        clis = FakeCLIs(codexConfig: home.appending(path: ".codex/config.toml"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    var environment: AgentEnvironment {
        var environment = AgentEnvironment(
            home: home, searchPath: [bin.path],
            processEnvironment: ["PATH": "/usr/bin:/bin", "HOME": home.path,
                                 "CODEX_HOME": home.appending(path: ".codex").path],
            workingDirectory: root.appending(path: "work"), wellKnownDirectories: [])
        environment.runner = clis
        return environment
    }

    var codexConfig: URL { home.appending(path: ".codex/config.toml") }

    static func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

/// The `claude` and `codex` CLIs (and `ditto`, for the bundle) as an in-memory ``ProgramRunner``: each keeps its
/// registration in memory, records every call, and answers with the real CLIs' texts and exit codes. A mode makes a
/// tool misbehave: `old` (a CLI without the subcommand), `garbage` (an answer in an unknown form), `hang` (it never
/// answers: the runner's deadline passes, which the real runner reports as a timed-out run).
final class FakeCLIs: ProgramRunner {
    enum Mode: Sendable { case normal, old, garbage, hang }

    struct Call: Sendable, Equatable {
        var tool: String
        var arguments: [String]
        var environment: [String: String]
        var directory: URL?
        var timeout: Duration
    }

    private struct State {
        var calls: [Call] = []
        var modes: [String: Mode] = [:]
        var claudeRegistration: String?
        var codexRegistration: Data?
        var codexPrefix = ""
        var codexSuffix = ""
        var dittoStatus: Int32 = 0
        var onDitto: (@Sendable ([String]) -> Void)?
    }

    private let state = Mutex(State())
    let codexConfig: URL

    init(codexConfig: URL) {
        self.codexConfig = codexConfig
    }

    // MARK: Test controls

    func setMode(_ tool: String, _ mode: Mode) { state.withLock { $0.modes[tool] = mode } }
    var calls: [Call] { state.withLock { $0.calls } }
    func calls(_ tool: String) -> [[String]] { calls.filter { $0.tool == tool }.map(\.arguments) }
    /// A tool's calls that weren't `--version`.
    func subcommands(_ tool: String) -> [[String]] { calls(tool).filter { $0.first != "--version" } }

    /// What `claude mcp add-json` stored: the JSON registration.
    var claudeRegistration: String? {
        get { state.withLock { $0.claudeRegistration } }
        set { state.withLock { $0.claudeRegistration = newValue } }
    }

    /// What `codex mcp get --json` answers, before the config's timeout is merged in.
    var codexRegistration: String? {
        get { state.withLock { $0.codexRegistration.map { String(decoding: $0, as: UTF8.self) } } }
        set { state.withLock { $0.codexRegistration = newValue.map { Data($0.utf8) } } }
    }

    /// What `codex mcp add` keeps before and after its own table when it rewrites config.toml.
    func setCodexConfigAround(prefix: String, suffix: String) {
        state.withLock { $0.codexPrefix = prefix; $0.codexSuffix = suffix }
    }

    /// `ditto -c`: its exit status, and a look at its arguments while the staging folder still exists.
    func setDitto(status: Int32 = 0, inspect: (@Sendable ([String]) -> Void)? = nil) {
        state.withLock { $0.dittoStatus = status; $0.onDitto = inspect }
    }

    // MARK: ProgramRunner

    func run(_ executable: URL, _ arguments: [String], environment: [String: String], directory: URL?,
             timeout: Duration) async throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        let tool = executable.lastPathComponent
        let mode = state.withLock { state -> Mode in
            state.calls.append(Call(tool: tool, arguments: arguments, environment: environment, directory: directory,
                                    timeout: timeout))
            return state.modes[tool] ?? .normal
        }
        if mode == .hang { return Self.timedOut }
        switch tool {
        case "claude": return claude(arguments, mode: mode)
        case "codex": return codex(arguments, mode: mode)
        case "ditto": return ditto(arguments)
        default: throw .couldNotStart("no such tool in the fake: \(tool)")
        }
    }

    /// What the real runner returns when the deadline passes: SIGTERM's status, nothing read, timed out.
    static let timedOut = ProcessRunner.Output(status: 15, stdout: Data(), stderr: Data(), timedOut: true)

    private static func answer(_ status: Int32, out: String = "", err: String = "") -> ProcessRunner.Output {
        ProcessRunner.Output(status: status, stdout: Data(out.utf8), stderr: Data(err.utf8), timedOut: false)
    }

    private func claude(_ a: [String], mode: Mode) -> ProcessRunner.Output {
        if a.first == "--version" { return Self.answer(0, out: "2.1.318 (Claude Code)\n") }
        if mode == .old { return Self.answer(1, err: "error: unknown command 'mcp'\n") }
        if mode == .garbage { return Self.answer(0, out: "Something else entirely\n") }
        let at = { (i: Int) in i < a.count ? a[i] : "" }
        switch (at(0), at(1)) {
        case ("mcp", "get"):
            guard let json = claudeRegistration,
                  let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                return Self.answer(1, err: "No MCP server named \"\(at(2))\". Configured servers: other\n")
            }
            let command = object["command"] as? String ?? ""
            let args = (object["args"] as? [String] ?? []).joined(separator: " ")
            return Self.answer(0, out: "\(at(2)):\n  Scope: User config (available in all your projects)\n"
                + "  Status: ✓ Connected\n  Type: stdio\n  Command: \(command)\n  Args: \(args)\n  Environment:\n\n"
                + "To remove this server, run: claude mcp remove \(at(2)) -s user\n")
        case ("mcp", "add-json"):
            guard at(2) == "--scope", at(3) == "user" else { return Self.answer(2, err: "wrong scope\n") }
            if claudeRegistration != nil {
                return Self.answer(1, err: "MCP server \(at(4)) already exists in user config\n")
            }
            claudeRegistration = at(5)
            return Self.answer(0, out: "Added stdio MCP server \(at(4)) to user config\n")
        case ("mcp", "remove"):
            guard at(2) == "--scope", at(3) == "user" else { return Self.answer(2, err: "wrong scope\n") }
            guard claudeRegistration != nil else {
                return Self.answer(1, err: "No user-scoped MCP server found with name: \(at(4))\n")
            }
            claudeRegistration = nil
            return Self.answer(0, out: "Removed MCP server \(at(4)) from user config\n")
        default:
            return Self.answer(2, err: "unexpected: \(a.joined(separator: " "))\n")
        }
    }

    private func codex(_ a: [String], mode: Mode) -> ProcessRunner.Output {
        if a.first == "--version" { return Self.answer(0, out: "codex-cli 0.171.0\n") }
        if mode == .old { return Self.answer(2, err: "error: unrecognized subcommand 'mcp'\n") }
        if mode == .garbage { return Self.answer(0, out: "not json\n") }
        let at = { (i: Int) in i < a.count ? a[i] : "" }
        switch (at(0), at(1)) {
        case ("mcp", "get"):
            guard at(3) == "--json" else { return Self.answer(2, err: "expected --json\n") }
            guard let stored = state.withLock({ $0.codexRegistration }) else {
                return Self.answer(1, err: "Error: No MCP server named '\(at(2))' found.\n")
            }
            // Codex reports the timeout config.toml sets for the server.
            let config = (try? String(contentsOf: codexConfig, encoding: .utf8)) ?? ""
            let setsTimeout = config.split(separator: "\n", omittingEmptySubsequences: false)
                .contains { $0 == "tool_timeout_sec = 600" }
            var answer = stored
            if setsTimeout, var object = try? JSONSerialization.jsonObject(with: stored) as? [String: Any] {
                object["tool_timeout_sec"] = 600.0
                if let merged = try? JSONSerialization.data(withJSONObject: object) { answer = merged }
            }
            return ProcessRunner.Output(status: 0, stdout: answer, stderr: Data(), timedOut: false)
        case ("mcp", "add"):
            let name = at(2)
            guard at(3) == "--", a.count > 4 else { return Self.answer(2, err: "expected --\n") }
            let command = a[4], args = Array(a.dropFirst(5))
            let object: [String: Any] = ["name": name, "enabled": true,
                                         "transport": ["type": "stdio", "command": command, "args": args]]
            let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let (prefix, suffix) = state.withLock { ($0.codexPrefix, $0.codexSuffix) }
            let config = prefix + "[mcp_servers.\(name)]\ncommand = \"\(escaped)\"\nargs = [\"--client\", \"codex\"]\n"
                + suffix
            do { try Data(config.utf8).write(to: codexConfig) } catch {
                return Self.answer(1, err: "Error: \(error)\n")
            }
            let data = try? JSONSerialization.data(withJSONObject: object)
            state.withLock { $0.codexRegistration = data }
            return Self.answer(0, out: "Added global MCP server '\(name)'.\n")
        case ("mcp", "remove"):
            let existed = state.withLock { state -> Bool in
                defer { state.codexRegistration = nil }
                return state.codexRegistration != nil
            }
            guard existed else { return Self.answer(1, err: "No MCP server named '\(at(2))' found.\n") }
            return Self.answer(0, out: "Removed global MCP server '\(at(2))'.\n")
        default:
            return Self.answer(2, err: "unexpected: \(a.joined(separator: " "))\n")
        }
    }

    /// `ditto -c -k … <staging> <output>`: shows the arguments to the test, then writes a placeholder archive.
    private func ditto(_ a: [String]) -> ProcessRunner.Output {
        let (status, inspect) = state.withLock { ($0.dittoStatus, $0.onDitto) }
        inspect?(a)
        guard status == 0 else { return Self.answer(status, err: "ditto: Couldn't read the source\n") }
        if a.first == "-c", let output = a.last {
            FileManager.default.createFile(atPath: output, contents: Data("PK".utf8))
        }
        return Self.answer(0)
    }
}
