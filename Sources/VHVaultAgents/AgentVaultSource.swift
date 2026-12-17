import Foundation
public import VHVaultEngine

/// What the app holds that AI apps' tools may reach: the vaults this Mac holds, and for each, where its engine runs now.
/// The app implements it over ``DesktopVaults`` (its own sessions, or the File Provider extension's engine while
/// Finder shows the vault); tests over engines of their own.
public protocol AgentVaultSource: Sendable {
    /// The vaults this Mac holds now.
    func heldVaults() async -> [HeldVault]
    /// The engine to run `uid`'s operations on now, or why there is none.
    func engine(for uid: String) async -> AgentVaultEngine
}

/// A vault this Mac holds, as the tools name it.
public struct HeldVault: Sendable, Hashable {
    public var uid: String
    public var name: String
    /// Finder shows it: the File Provider extension runs its engine.
    public var inFinder: Bool

    public init(uid: String, name: String, inFinder: Bool) {
        self.uid = uid
        self.name = name
        self.inFinder = inFinder
    }
}

public enum AgentVaultEngine: Sendable {
    case ready(any VaultEngineAccess)
    /// No engine now, and why in words the AI app may read (no path, no name).
    case unavailable(String)
}

/// Runs ``EngineRequest``s on one vault's engine, wherever it is.
public protocol VaultEngineAccess: Sendable {
    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer
}

/// The app's own engine of a vault (its session's): each operation on the engine's queue, and every change told to
/// `changed` (the session publishes it shortly after; `true`: a write met another edit, both kept).
public struct LocalEngineAccess: VaultEngineAccess {
    let vault: Vault
    let changed: @Sendable (_ conflict: Bool) async -> Void

    public init(vault: Vault, changed: @escaping @Sendable (_ conflict: Bool) async -> Void) {
        self.vault = vault
        self.changed = changed
    }

    public func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        let outcome: Result<EngineAnswer, EngineOpFailure>
        do {
            outcome = try await vault.perform { v throws(VaultError) in
                do throws(EngineOpFailure) { return .success(try EngineOps.run(request, on: v)) } catch { return .failure(error) }
            }
        } catch {
            throw EngineOpFailure(error)
        }
        let result = try outcome.get()
        if request.changes {
            if case .entry(_, let conflict) = result { await changed(conflict) } else { await changed(false) }
        }
        return result
    }
}

extension EngineRequest {
    /// Whether it changes the vault (a publish follows).
    public var changes: Bool {
        switch self {
        case .position, .snapshot, .read: false
        case .write, .mkdir, .rename, .move, .copyFile, .trash: true
        }
    }
}

