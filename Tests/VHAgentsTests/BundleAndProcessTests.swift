import Foundation
import Synchronization
import Testing
import VHCore
@testable import VHAgents

@Suite struct MCPBundleTests {
    /// What was in the staging folder when `ditto` was asked to zip it: each file's bytes and mode.
    struct Staged: Sendable {
        var files: [String: Data] = [:]
        var modes: [String: Int] = [:]
    }

    static func snapshot(_ folder: URL) -> Staged {
        var staged = Staged()
        let manager = FileManager.default
        guard let names = manager.subpaths(atPath: folder.path(percentEncoded: false)) else { return staged }
        for name in names {
            let url = folder.appending(path: name)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            staged.files[name] = try? Data(contentsOf: url)
            staged.modes[name] = (try? manager.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.posixPermissions] as? Int
        }
        return staged
    }

    /// Worth: a bundle missing MANIFEST.md's required fields, a launcher that isn't executable or doesn't exec this
    /// bridge, `ditto` flags that would put AppleDouble files or lose modes, or a staging folder left behind.
    @Test func bundleIsStagedWithTheRequiredFieldsAndZipped() async throws {
        let stubs = try StubHome()
        defer { stubs.remove() }
        let staged = Mutex(Staged())
        stubs.clis.setDitto { arguments in
            if arguments.count >= 2 { staged.withLock { $0 = MCPBundleTests.snapshot(URL(fileURLWithPath: arguments[arguments.count - 2])) } }
        }
        let icon = Data([0x89, 0x50, 0x4E, 0x47])
        let bundle = try await MCPBundle(bridge: stubs.bridge, version: "1.2.3", iconPNG: icon)
            .build(in: stubs.root, runner: stubs.clis)
        #expect(bundle.pathExtension == "mcpb")
        #expect(bundle.lastPathComponent == "Vaulthalla Desktop.mcpb")
        // Only the bundle is left; the staging folder is gone.
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.deletingLastPathComponent().path)
            == ["Vaulthalla Desktop.mcpb"])

        let zip = try #require(stubs.clis.calls("ditto").first)
        #expect(Array(zip.prefix(6)) == ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl"])
        #expect(zip.count == 8 && zip.last == bundle.path(percentEncoded: false))

        let files = staged.withLock { $0 }
        #expect(Set(files.files.keys) == ["manifest.json", "server/vaulthalla-mcp", "icon.png"])
        let data = try #require(files.files["manifest.json"])
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        // Required: manifest_version, name, version, description, author.name, server (type, entry_point, mcp_config).
        #expect(manifest["manifest_version"] as? String == "0.3")
        #expect(manifest["name"] as? String == "vaulthalla-desktop")
        #expect(manifest["version"] as? String == "1.2.3")
        #expect((manifest["description"] as? String)?.isEmpty == false)
        #expect((manifest["author"] as? [String: Any])?["name"] as? String == "Valkyrian Labs LLC")
        let server = try #require(manifest["server"] as? [String: Any])
        #expect(server["type"] as? String == "binary")
        #expect(server["entry_point"] as? String == "server/vaulthalla-mcp")
        let config = try #require(server["mcp_config"] as? [String: Any])
        #expect(config["command"] as? String == "${__dirname}/server/vaulthalla-mcp")
        #expect(config["args"] as? [String] == [])
        #expect(manifest["icon"] as? String == "icon.png")
        #expect(files.files["icon.png"] == icon)
        #expect((manifest["compatibility"] as? [String: Any])?["platforms"] as? [String] == ["darwin"])
        #expect(manifest["tools_generated"] as? Bool == true)
        // Nothing user-facing names a service that isn't available.
        #expect(!String(decoding: data, as: UTF8.self).contains("Cloud"))

        #expect(files.modes["server/vaulthalla-mcp"] == 0o755)
        let launcher = try #require(files.files["server/vaulthalla-mcp"])
        #expect(String(decoding: launcher, as: UTF8.self) == MCPBundle(bridge: stubs.bridge, version: "1.2.3").launcher)
    }

    /// Worth: a failed zip reported as a bundle, or leaving a half-made folder in the temporary directory.
    @Test func aZipFailureIsTypedAndLeavesNothing() async throws {
        let stubs = try StubHome()
        defer { stubs.remove() }
        let out = stubs.root.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        stubs.clis.setDitto(status: 1)
        await #expect(throws: MCPBundle.Failure.zip("ditto: Couldn't read the source")) {
            _ = try await MCPBundle(bridge: stubs.bridge, version: "1.2.3").build(in: out, runner: stubs.clis)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    /// Worth: the launcher's quoting: the bridge path single-quoted whole (a quote inside closed, escaped, reopened)
    /// so nothing in it is interpreted, the fixed client argument, and the path read back from it for display.
    @Test func theLauncherQuotesThePathWhole() {
        let path = #"/Users/x/Down'loads/Vault "halla" $(touch pwned) `x`.app/Contents/Helpers/vaulthalla-mcp"#
        let launcher = MCPBundle(bridge: URL(fileURLWithPath: path), version: "1.2.3").launcher
        let exec = launcher.split(separator: "\n").filter { $0.hasPrefix("exec ") }
        #expect(exec == [#"exec '/Users/x/Down'\''loads/Vault "halla" $(touch pwned) `x`.app/Contents/Helpers/vaulthalla-mcp' --client claude-desktop "$@""#])
        #expect(launcher.hasPrefix("#!/bin/sh\n"))
        #expect(ClaudeDesktopIntegration.registeredPath(in: launcher) == path)
    }

    /// Worth: the real boundary the fake can't show: `ditto` keeps the launcher's mode in the archive and /bin/sh runs
    /// the unpacked launcher, exec'ing the bridge at its exact path (quotes, spaces, `$(...)`) with its arguments.
    @Test(.enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"), .timeLimit(.minutes(1)))
    func realBundleUnzipsAndItsLauncherExecsTheBridge() async throws {
        let stubs = try StubHome()
        defer { stubs.remove() }
        let bundle = try await MCPBundle(bridge: stubs.bridge, version: "1.2.3").build(in: stubs.root)
        let unpacked = stubs.root.appending(path: "unpacked", directoryHint: .isDirectory)
        let unzip = try await ProcessRunner().run(URL(fileURLWithPath: "/usr/bin/ditto"),
                                                  ["-x", "-k", bundle.path, unpacked.path],
                                                  environment: [:], timeout: .seconds(10))
        #expect(unzip.status == 0 && !unzip.timedOut)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: unpacked.path)) == ["manifest.json", "server"])
        let launcher = unpacked.appending(path: "server/vaulthalla-mcp")
        let mode = try FileManager.default.attributesOfItem(atPath: launcher.path)[.posixPermissions] as? Int
        #expect(mode == 0o755)
        let ran = try await ProcessRunner().run(launcher, ["extra arg"], environment: ["PATH": "/usr/bin:/bin"],
                                                directory: stubs.root, timeout: .seconds(10))
        #expect(ran.status == 0 && !ran.timedOut)
        #expect(ran.stdoutText == "[--client][claude-desktop][extra arg]")
        #expect(!FileManager.default.fileExists(atPath: stubs.root.appending(path: "pwned").path))
    }

    /// Worth: Claude desktop's install state read wrongly (stale vs current launcher), anything written into
    /// Claude's folders, or add not handing back a bundle to open with Claude.
    @Test func claudeDesktopReadsItsInstallsReadOnly() async throws {
        let stubs = try StubHome()
        defer { stubs.remove() }
        let app = stubs.root.appending(path: "Claude.app", directoryHint: .isDirectory)
        var claude = ClaudeDesktopIntegration(environment: stubs.environment, version: "1.2.3")
        claude.locateApplication = { _ in app }
        var other = claude
        other.locateApplication = { _ in nil }
        #expect(await other.status(bridge: stubs.bridge) == .notInstalled)

        // No extensions folder yet: not added.
        #expect(await claude.status(bridge: stubs.bridge).registration == .notAdded)

        let installed = claude.extensionsDirectory.appending(path: "local.mcpb.valkyrian-labs-llc.vaulthalla-desktop")
        try FileManager.default.createDirectory(at: installed.appending(path: "server"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claude.extensionsDirectory.appending(path: "ant.dir.other"),
                                                withIntermediateDirectories: true)
        try #"{"name":"vaulthalla-desktop"}"#.write(to: installed.appending(path: "manifest.json"), atomically: true,
                                                    encoding: .utf8)
        let moved = MCPBundle(bridge: URL(fileURLWithPath: "/Users/x/Down'loads/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp"),
                              version: "1.2.3").launcher
        try moved.write(to: installed.appending(path: MCPBundle.launcherPath), atomically: true, encoding: .utf8)
        #expect(await claude.status(bridge: stubs.bridge).registration
            == .stale(registered: "/Users/x/Down'loads/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp"))

        try MCPBundle(bridge: stubs.bridge, version: "9.9.9").launcher
            .write(to: installed.appending(path: MCPBundle.launcherPath), atomically: true, encoding: .utf8)
        #expect(await claude.status(bridge: stubs.bridge).registration == .current)

        guard case .openBundle(let bundle, let application) = await claude.add(bridge: stubs.bridge) else {
            Issue.record("no bundle"); return
        }
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        #expect(application == app)
        #expect(FileManager.default.fileExists(atPath: bundle.path))
        // The bundle was zipped through the environment's runner.
        #expect(stubs.clis.calls("ditto").count == 1)
        #expect(await claude.remove(bridge: stubs.bridge) == .manual(ClaudeDesktopIntegration.removeInstructions))
    }
}

@Suite struct ProcessAndEnvironmentTests {
    /// Worth: the one real process boundary everything else fakes: arguments reach the program verbatim (never through
    /// a shell), stdout, stderr and the exit status come back, and a program past its deadline is killed and reaped
    /// (nothing left running to hold the pipes).
    @Test(.enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"), .timeLimit(.minutes(1)))
    func realProcessRunnerRunsCapturesAndKillsOnTimeout() async throws {
        let stubs = try StubHome()
        defer { stubs.remove() }
        let runner = ProcessRunner()
        let tricky = [#"a b"#, #""quoted""#, "it's", "$(touch pwned)", "`touch pwned`", "; touch pwned", "*", "", "\n"]
        let echoed = try await runner.run(stubs.bridge, tricky, environment: [:], directory: stubs.root,
                                          timeout: .seconds(10))
        #expect(echoed.status == 0 && !echoed.timedOut)
        #expect(echoed.stdoutText == tricky.map { "[\($0)]" }.joined())
        #expect(!FileManager.default.fileExists(atPath: stubs.root.appending(path: "pwned").path))

        let failing = try await runner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo out; echo err >&2; exit 3"],
                                           environment: [:], timeout: .seconds(10))
        #expect(failing.status == 3 && failing.stdoutText == "out\n" && failing.stderrText == "err\n")

        // The shell prints its pid and becomes `sleep` (exec: no grandchild), so the pid is the program the runner
        // must kill. Bounded by the runner itself: SIGTERM at 300 ms, SIGKILL 2 s later, done 2 s after that at most.
        let start = ContinuousClock.now
        let slow = try await runner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo $$; exec /bin/sleep 30"],
                                        environment: [:], timeout: .milliseconds(300))
        #expect(slow.timedOut)
        #expect(ContinuousClock.now - start < .seconds(10))
        let pid = try #require(pid_t(slow.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "the timed-out program is still there")
    }

    /// Worth: a CLI that can't be started must be a typed failure, never a crash or a hang (no process is spawned).
    @Test func aProgramThatCantStartIsATypedFailure() async {
        await #expect(throws: ProcessRunner.Failure.self) {
            _ = try await ProcessRunner().run(URL(fileURLWithPath: "/nonexistent/claude"), [], environment: [:],
                                              timeout: .seconds(1))
        }
    }

    /// Worth: a chatty program growing memory without bound (each stream is capped and the rest dropped).
    @Test func outputIsCappedPerStream() {
        let run = Run()
        let finished = Mutex<ProcessRunner.Output?>(nil)
        run.onFinish { output in finished.withLock { $0 = output } }
        let chunk = Data(repeating: 0x79, count: ProcessRunner.outputLimit / 2 + 1)
        run.append(chunk, stderr: false)
        run.append(chunk, stderr: false)
        run.append(chunk, stderr: false)
        run.append(Data("err".utf8), stderr: true)
        run.append(Data(), stderr: false)
        run.append(Data(), stderr: true)
        run.terminated(0)
        let output = finished.withLock { $0 }
        #expect(output?.stdout.count == ProcessRunner.outputLimit)
        #expect(output?.stdout.allSatisfy { $0 == 0x79 } == true)
        #expect(output?.stderrText == "err")
        #expect(output?.timedOut == false)
    }

    /// Worth: a run reported before all its output was read, or never reported when a grandchild keeps a pipe open
    /// (the grace period's `finishNow`), or reported twice.
    @Test func aRunFinishesOnceWhenExitedAndDrainedOrForced() {
        let run = Run()
        let reports = Mutex<[ProcessRunner.Output]>([])
        run.onFinish { output in reports.withLock { $0.append(output) } }
        run.append(Data("out".utf8), stderr: false)
        run.append(Data(), stderr: false)
        run.terminated(3)
        // stderr is still open (a grandchild holds it): not finished yet.
        #expect(reports.withLock { $0.isEmpty })
        #expect(run.hasTerminated)
        let calledAtOnce = Mutex(false)
        run.onTerminated { calledAtOnce.withLock { $0 = true } }
        #expect(calledAtOnce.withLock { $0 }, "a run that already ended starts the grace period at once")
        #expect(!run.markTimedOut(), "an ended run can't time out")
        run.finishNow()
        run.finishNow()
        run.append(Data(), stderr: true)
        let all = reports.withLock { $0 }
        #expect(all == [ProcessRunner.Output(status: 3, stdout: Data("out".utf8), stderr: Data(), timedOut: false)])
    }

    /// Worth: a program killed at its deadline reported as an ordinary exit.
    @Test func aRunPastItsDeadlineIsReportedAsTimedOut() {
        let run = Run()
        let reports = Mutex<[ProcessRunner.Output]>([])
        run.onFinish { output in reports.withLock { $0.append(output) } }
        #expect(run.markTimedOut())
        run.append(Data(), stderr: false)
        run.append(Data(), stderr: true)
        #expect(reports.withLock { $0.isEmpty }, "no report before the program has ended")
        run.terminated(15)
        #expect(reports.withLock { $0 } == [ProcessRunner.Output(status: 15, stdout: Data(), stderr: Data(), timedOut: true)])
    }

    /// Worth: a CLI found in the wrong place first, or a directory or non-executable file taken for it.
    @Test func locatesWellKnownLocationsFirstThenThePath() throws {
        let stubs = try StubHome()
        defer { stubs.remove() }
        let local = stubs.home.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        var environment = stubs.environment
        environment.wellKnownDirectories = [local.path, "relative/ignored"]
        #expect(environment.locate("claude")?.url == stubs.bin.appending(path: "claude"))
        #expect(environment.locate("claude")?.discovery == .loginShellPath)
        try StubHome.write("#!/bin/sh\n", to: local.appending(path: "claude"))
        #expect(environment.locate("claude")?.url == local.appending(path: "claude"))
        #expect(environment.locate("claude")?.discovery == .wellKnownLocation)
        // A directory or a non-executable file of that name doesn't count.
        try FileManager.default.createDirectory(at: stubs.bin.appending(path: "nothing"), withIntermediateDirectories: true)
        #expect(environment.locate("nothing") == nil)
        #expect(AgentEnvironment.defaultWellKnownDirectories(home: stubs.home).contains("/opt/homebrew/bin"))
    }

    /// Worth: login-shell noise (motd, relative entries, duplicates) leaking into the search path.
    @Test func loginShellPathIsReadFromTheMarkedLineOnly() {
        let output = "Welcome!\n/etc/motd noise\n\n__VAULTHALLA_PATH__/opt/homebrew/bin:relative:/usr/bin:/opt/homebrew/bin\n"
        #expect(AgentEnvironment.parsePathOutput(output) == ["/opt/homebrew/bin", "/usr/bin"])
        #expect(AgentEnvironment.parsePathOutput("no marker") == [])
        #expect(!AgentEnvironment.printPathProgram.contains("/Users"))
    }

    /// Worth: registering a bridge path that won't exist later (temporary folder), or blocking a stable one.
    @Test func bridgeLocationBlocksPathsThatWontLast() throws {
        let stubs = try StubHome()
        defer { stubs.remove() }
        #expect(BridgeLocation.check(stubs.root.appending(path: "missing")) == .missing)
        // In a temporary folder.
        guard case .unstable = BridgeLocation.check(stubs.bridge) else { Issue.record(); return }
        #expect(!BridgeLocation.check(stubs.bridge).allowsAdding)
        #expect(BridgeLocation.stable(inApplications: false).allowsAdding)
    }

    /// Worth: a moved, hand-made or other-client registration classified as current (or the reverse).
    @Test func classifiesRegistrations() {
        let bridge = BridgeCommand(executable: URL(fileURLWithPath: "/Applications/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp"),
                                   client: .codex)
        #expect(bridge.classify(command: bridge.path, arguments: ["--client", "codex"]) == .current)
        #expect(bridge.classify(command: "/Applications/./Vaulthalla.app/Contents/Helpers/vaulthalla-mcp",
                                arguments: ["--client", "codex"]) == .current)
        #expect(bridge.classify(command: bridge.path, arguments: []) == .handMade)
        #expect(bridge.classify(command: bridge.path, arguments: ["--client", "claude-code"])
            == .stale(registered: bridge.path + " --client claude-code"))
        #expect(bridge.classify(command: "/elsewhere/vaulthalla-mcp", arguments: []) == .stale(registered: "/elsewhere/vaulthalla-mcp"))
    }
}
