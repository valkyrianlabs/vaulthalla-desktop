import Foundation
public import VHAgentWire
public import VHCore
public import VHVaultAccess
import OSLog
import VHVaultEngine

/// The app's answer to the bridge (design/lite-node.md, "This Mac is a node to AI apps"): this Mac's own vaults as one
/// more node's tools. Which tools an app is offered, `vaults_accessible_list`, the lock and the log are here; a file
/// tool's call is vl-mcp's flow (`vl_mcp_prepare`, then `vl_mcp_run`), the library vaulthalla-server shares, asking
/// ``FileHost`` (this Mac's vaults, ``AIAppGrants`` through vl-rbac's tree rules) on a thread of ``BlockingBridge``'s.
///
/// - **One app, its grants.** The request names its AI app (`--client`); an unknown one gets nothing. A vault the app
///   has no enabled grant on doesn't exist for it, in lists, errors and counts alike.
/// - **The lock.** While the app is locked with AI apps paused, everything is turned away, and a call under way stops
///   at its next question.
/// - **Logs** hold the tool and the outcome's code, never a path, a name or content.
public final class ThisMacTools: Sendable {
    let grants: AIAppGrants
    let source: any AgentVaultSource
    let isPaused: @Sendable () -> Bool
    let bridge: BlockingBridge
    let trees = TreeCache()
    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "ai-tools")

    public convenience init(grants: AIAppGrants, source: any AgentVaultSource, isPaused: @escaping @Sendable () -> Bool) {
        self.init(grants: grants, source: source, limits: BlockingBridge.Limits(), isPaused: isPaused)
    }

    init(grants: AIAppGrants, source: any AgentVaultSource, limits: BlockingBridge.Limits,
         isPaused: @escaping @Sendable () -> Bool) {
        self.grants = grants
        self.source = source
        self.isPaused = isPaused
        bridge = BlockingBridge(limits: limits)
    }

    /// What the app's lock and the bridge say while AI apps are paused (the bridge's own words).
    public static let pausedText = "Vaulthalla Desktop is locked. Unlock it to let AI apps work."

    public func handle(_ request: AgentRequest) async -> AgentAnswer {
        guard let client = request.agent else {
            return AgentAnswer(refused: "This bridge didn't say which AI app it serves, so this Mac offers it nothing.",
                               reason: .unknownClient)
        }
        if isPaused() { return AgentAnswer(refused: Self.pausedText, reason: .paused) }
        switch request.method {
        case .list:
            return AgentAnswer(tools: await tools(for: client))
        case .call:
            let name = request.name ?? ""
            let called = await call(name, request.arguments ?? [:], client: client)
            if called.paused { return AgentAnswer(refused: Self.pausedText, reason: .paused) }
            return AgentAnswer(result: called.result)
        }
    }

    // MARK: tools/list

    /// The held vaults this app has an enabled grant on.
    func grantedVaults(_ client: AgentClient) async -> [HeldVault] {
        guard grants.state.book != nil else { return [] }
        return await source.heldVaults().filter { grants.grant(client, $0.uid)?.enabled == true }
    }

    /// The tools this app is offered now, by name.
    func offered(_ client: AgentClient) async -> Set<String> {
        let vaults = await grantedVaults(client)
        var permissions: Set<String> = []
        for vault in vaults {
            guard let grant = grants.grant(client, vault.uid) else { continue }
            permissions.formUnion(grants.role(grant.role)?.granted ?? [])
            for o in grant.overrides where o.enabled && o.effect == .allow { permissions.insert(o.permission) }
        }
        return ThisMacCatalog.offeredNames(permissions, anyGrant: !vaults.isEmpty)
    }

    public func tools(for client: AgentClient) async -> [JSONValue] {
        ThisMacCatalog.definitions(await offered(client))
    }

    /// Which apps have any enabled grant on a vault held here (what the bridge's hint says while the app is closed).
    public func clientsWithAccess() async -> [AgentClient] {
        var out: [AgentClient] = []
        for client in AgentClient.allCases where !(await grantedVaults(client)).isEmpty { out.append(client) }
        return out
    }

    // MARK: tools/call

    /// What a call answered; `paused`: the app was locked while it ran, so nothing more was done.
    struct Called: Sendable {
        var result: JSONValue
        /// The flow's verdict ("done", or a refusal and which path it is about); nil for a call that didn't run it.
        var outcome: (refusal: String, at: String)?
        var paused = false
    }

    func call(_ name: String, _ arguments: JSONValue, client: AgentClient) async -> Called {
        let offered = await offered(client)
        if name == ThisMacCatalog.vaultsListName, offered.contains(name) {
            Self.log.info("\(name, privacy: .public): done")
            return Called(result: await vaultsList(client))
        }
        // Every call is checked here, whatever the bridge did: an unknown or unoffered tool, bad arguments, a path the
        // library refuses, too much data, a delete without the human's confirmation.
        let prepared: PreparedFileCall
        switch VLMcpFileTools.prepare(name, arguments, offered: offered) {
        case .finished(let result):
            Self.log.info("tools/call finished before running")
            return Called(result: result)
        case .request(let p): prepared = p
        }
        var vaults: [(vault: HeldVault, engine: AgentVaultEngine)] = []
        for vault in await grantedVaults(client) { vaults.append((vault, await source.engine(for: vault.uid))) }
        // The flow on one of the bridge's threads, its host made and gone there.
        let grants = grants, trees = trees, isPaused = isPaused, list = vaults
        let ran = await bridge.run(key: client.rawValue) { blocking in
            let host = FileHost(client: client, grants: grants, vaults: list, trees: trees, isPaused: isPaused,
                                blocking: blocking)
            let result = host.run(prepared)
            return (result, host.fault == .paused)
        }
        guard let (result, paused) = ran else {
            Self.log.info("\(name, privacy: .public): abandoned")
            return Called(result: VLMcpFileTools.error("The call was abandoned."))
        }
        Self.log.info("\(name, privacy: .public): \(paused ? "paused" : result.refusal, privacy: .public)")
        return Called(result: result.result, outcome: (result.refusal, result.at), paused: paused)
    }

    func vaultsList(_ client: AgentClient) async -> JSONValue {
        var rows: [JSONValue] = []
        for vault in await grantedVaults(client) {
            guard let grant = grants.grant(client, vault.uid) else { continue }
            let browse = grants.decide(client, .list, in: vault.uid, path: "/", exists: true, isDirectory: true).allowed
            var row: JSONObject = [
                "name": .string(vault.name), "vault_uid": .string(vault.uid), "browse": .bool(browse), "manage": false,
                "via": ["vault_role"], "is_active": true, "in_finder": .bool(vault.inFinder),
            ]
            if let role = grants.role(grant.role) { row["role"] = .string(role.name) }
            rows.append(.object(row))
        }
        // As `vh vault list --accessible --json` answers a node's: the JSON as text.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = (try? encoder.encode(JSONValue.object(["vaults": .array(rows)]))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return ["content": [["type": "text", "text": .string(text)]], "isError": false]
    }
}
