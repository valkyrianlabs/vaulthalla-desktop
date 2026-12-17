// vaulthalla-mcp: Vaulthalla Desktop's MCP bridge. An MCP client (Claude Code, Codex) starts it as a stdio server; it
// reaches every node this Mac is paired with through the node's remote MCP, with the device keys the app created.
// See design/architecture.md §5 and Sources/VHMCP.
//
// stdout carries only protocol messages; diagnostics go to stderr (VAULTHALLA_MCP_LOG=debug|info|warning|error) and
// never include tool arguments or results.
//
// Arguments:
//   --client <claude-code|claude-desktop|codex>   the AI app this bridge serves; nodes switched off for it in
//                            Settings → Agents (agent-access.json beside the registry) are hidden and refused.
//                            Without it, every paired node is served (a registration made by hand).
//                            Whatever the client, every tool is refused while app-lock.json beside the registry says
//                            the app is locked with "Pause AI apps while Vaulthalla is locked" on.
//                            With a client, This Mac is one more node when the person gave that app access to vaults
//                            this Mac holds: the running app serves it over a Unix socket in the App Group container
//                            (VHAgentWire), after each side checks the other's code signature.
//
// Environment:
//   VAULTHALLA_MCP_TIMEOUT   seconds a tool call may take (default 600, 0 = no limit)
//   VAULTHALLA_MCP_REGISTRY  the node registry to read. Default: wherever the app keeps it (RegistryLocation): the
//                            App Group container (~/Library/Group Containers/<TEAM>.sh.vaulthalla.app/nodes.json)
//                            once the app migrated it there, else ~/Library/Application Support/Vaulthalla/nodes.json

import Foundation
import VHCore
import VHMCP
import VHNodes

signal(SIGPIPE, SIG_IGN)

let client: AgentClient?
switch BridgeArguments.parse(CommandLine.arguments.dropFirst()) {
case .success(let parsed): client = parsed
case .failure(let refusal):
    FileHandle.standardError.write(Data((refusal.description + "\n").utf8))
    exit(64)  // EX_USAGE
}

let environment = ProcessInfo.processInfo.environment
let level: BridgeLog.Level = switch environment["VAULTHALLA_MCP_LOG"]?.lowercased() {
case "debug": .debug
case "warning": .warning
case "error": .error
default: .info
}
let log = BridgeLog.standardError(minimum: level)

var settings = MCPBridge.Settings()
settings.version = Bundle.vaulthallaVersion
if !settings.apply(environment: environment) {
    log(.warning, "VAULTHALLA_MCP_TIMEOUT isn't a number of seconds; using the default")
}

// With the App Group entitlement the group's registry; without it (a plain or `swift run` build) the marker the app's
// migration left in Application Support leads there, so the bridge reads the registry the app owns either way.
let registryURL = environment["VAULTHALLA_MCP_REGISTRY"].map { URL(fileURLWithPath: $0) }
    ?? RegistryLocation.resolve(in: .current()).registryURL
settings.client = client
settings.accessURL = AgentAccess.fileURL(besideRegistry: registryURL)
// "Pause AI apps while Vaulthalla is locked" (Settings ▸ Security): the app's lock state beside the registry.
settings.lockURL = AppLockShare.fileURL(besideRegistry: registryURL)
// This Mac as a node (its own vaults, served by the running app over the socket in the App Group container), for a
// bridge that knows its client only, and only while the app's Desktop vaults switch is on.
if client != nil { settings.thisMac = AppLink() }
// A credential consumer (design/architecture.md §3): no lease, so the registry and the keys are read-only here.
let registry = NodeStore(fileURL: registryURL)
let writer = StandardIO.Writer()
let bridge = MCPBridge(
    registry: registry,
    connector: KeychainNodeConnector(keys: .standard(), registry: registry, client: client,
                                     access: { [accessURL = settings.accessURL!] in try AgentAccess.load(from: accessURL) }),
    settings: settings,
    log: log,
    output: { data in await writer.write(data) })

log(.info, "serving \(registryURL.path) over stdio" + (client.map { " for \($0.rawValue)" } ?? ""))
await bridge.run(lines: StandardIO.lines())
exit(0)

extension Bundle {
    /// The enclosing app's version when the helper runs from `Vaulthalla.app/Contents/Helpers`, else "dev".
    static var vaulthallaVersion: String {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", let bundle = Bundle(url: app),
              let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
        else { return "dev" }
        return version
    }
}
