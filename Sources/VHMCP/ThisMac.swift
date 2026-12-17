public import Foundation
public import VHAgentWire
public import VHCore

/// This Mac as one more node to an AI app (design/lite-node.md, "This Mac is a node to AI apps"): the vaults this Mac
/// holds, served by the running app over the local wire (``AgentWire``), never by the bridge, which holds no key, engine
/// or grant and links none of the This Mac modules. It is a tool target beside the paired nodes, never a `Node`: it
/// isn't in the registry and the Servers space never sees it.
public enum ThisMac {
    /// Its `node` value: reserved. Registry ids are `local-<uuid>` and a daemon's node id is a UUID, so neither can be it.
    public static let id = NodeID(rawValue: "this-mac")
    public static let name = "This Mac"

    static var target: ToolTarget { ToolTarget(id: id, displayName: name) }

    /// What `vh_help`, `vh_read` and `vh_run` answer on this Mac: there is no `vh` command line here.
    static func noCommandLine(_ tool: String) -> String {
        "\(tool) isn't offered on This Mac: it has no vh command line. Use vaults_accessible_list and the fs_ tools "
            + "(fs_list, fs_read, fs_write, fs_mkdir, fs_rename, fs_copy, fs_delete) with node \"\(id.rawValue)\"."
    }

    /// When This Mac is listed but the app doesn't answer.
    static let closedText = "Vaulthalla must be open to use This Mac's vaults. Ask the person to open Vaulthalla; nothing was run."
}

/// How the bridge reaches the app for This Mac. ``AppLink`` is the real one; tests stand in their own.
public protocol ThisMacLink: Sendable {
    /// Whether this Mac's vaults are offered at all (`DesktopVaultsFeature`, read from the app's preferences).
    func isEnabled() -> Bool
    func send(_ request: AgentRequest) async throws(AgentWireError) -> AgentAnswer
    /// The clients the app last said have access somewhere (its hint for while it is closed).
    func clientsWithAccess() -> Set<String>
    /// The app's word that tools changed.
    func changes() -> AsyncStream<Void>
}

/// The real link: the socket in the App Group container, the app's signature checked before anything is sent.
public struct AppLink: ThisMacLink {
    let client: AppSocketClient

    public init(client: AppSocketClient = .standard()) {
        self.client = client
    }

    public func isEnabled() -> Bool { DesktopVaultsFeature.isEnabledForApp() }

    public func send(_ request: AgentRequest) async throws(AgentWireError) -> AgentAnswer {
        try await client.send(request)
    }

    public func clientsWithAccess() -> Set<String> { AgentAccessHint.read(in: client.location) }

    public func changes() -> AsyncStream<Void> { AgentToolsChanged.stream() }
}
