import FileProvider
import Foundation
import os
import Synchronization
import VHAgentWire
import VHCore
import VHReplica
import VHVault
import VHVaultAccess
import VHVaultAgents

/// AI apps' tools on this Mac's own vaults, served to Vaulthalla's MCP bridge (design/lite-node.md, "This Mac is a node
/// to AI apps"): the socket in the App Group container (``AgentServer``, accepting only the bridge by its signature),
/// the tools (``ThisMacTools``, every request decided by the grants), the vaults as this app holds them
/// (``AppVaultSource``), the lock, and the word to the bridges when what an app may do changes. Made only with
/// ``DesktopVaultsFeature`` on: off, there is no socket and no tool.
@MainActor
final class AIAppsService {
    let tools: ThisMacTools
    private let server: AgentServer
    private let location: AgentSocketLocation
    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "ai-tools")

    init(grants: AIAppGrants, vaults: DesktopVaultsModel, paused: AgentPauseFlag) {
        let source = AppVaultSource(model: vaults)
        tools = ThisMacTools(grants: grants, source: source, isPaused: { paused.isPaused })
        location = AgentSocketLocation.current()
        let tools = tools
        let check = CodeSignaturePeerCheck(identifier: CodeSignaturePeerCheck.bridgeIdentifier)
        if !check.isEnforcing {
            Self.log.notice("this build has no team: AI apps' bridge is accepted by user only in a debug build, never in a release")
        }
        server = AgentServer(location: location, peerCheck: check,
                             log: { line in Logger(subsystem: "sh.vaulthalla.app", category: "ai-tools").info("\(line, privacy: .public)") }) {
            await tools.handle($0)
        }
    }

    func start() {
        do {
            try server.start()
        } catch {
            Self.log.error("AI apps can't reach this Mac's vaults: \(error.description, privacy: .public)")
        }
        changed()
    }

    func stop() {
        server.stop()
        AgentToolsChanged.post()
    }

    /// Grants, the lock or the vaults changed: the hint for a closed app is rewritten and every bridge asks again.
    func changed() {
        let tools = tools, location = location
        Task.detached {
            let clients = await tools.clientsWithAccess().map(\.rawValue)
            try? AgentAccessHint.write(clients, in: location)
            AgentToolsChanged.post()
        }
    }
}

/// Whether AI apps are paused by the app lock, readable from any thread (the tools ask it on every request).
nonisolated final class AgentPauseFlag: Sendable {
    private let paused = Mutex(false)
    private let listeners = Mutex<[@Sendable () -> Void]>([])

    var isPaused: Bool { paused.withLock { $0 } }

    func set(_ value: Bool) {
        let changed = paused.withLock { old in
            defer { old = value }
            return old != value
        }
        if changed { for listener in listeners.withLock({ $0 }) { listener() } }
    }

    func onChange(_ listener: @escaping @Sendable () -> Void) { listeners.withLock { $0.append(listener) } }
}

/// The vaults this app holds, for the tools: its own engine while it runs it, the File Provider extension's while
/// Finder shows the vault.
nonisolated final class AppVaultSource: AgentVaultSource, @unchecked Sendable {
    private weak var model: DesktopVaultsModel?
    private let finder = Mutex<[String: FinderEngineAccess]>([:])

    init(model: DesktopVaultsModel) {
        self.model = model
    }

    func heldVaults() async -> [HeldVault] {
        await MainActor.run {
            guard let model else { return [] }
            return model.held.map { HeldVault(uid: $0.uid, name: $0.name, inFinder: model.inFinder.contains($0.uid)) }
        }
    }

    func engine(for uid: String) async -> AgentVaultEngine {
        guard let vaults = await MainActor.run(body: { model?.vaults }), let session = await vaults.session(uid) else {
            return .unavailable("This vault isn't open on this Mac yet. Try again in a moment.")
        }
        if await session.engineHandedOver {
            let access = finder.withLock { cache in
                if let known = cache[uid] { return known }
                let made = FinderEngineAccess(uid: uid)
                cache[uid] = made
                return made
            }
            return .ready(access)
        }
        finder.withLock { $0[uid] = nil }
        guard let vault = await session.openedVault() else {
            return .unavailable("This vault isn't open on this Mac yet (it may be waiting for its storage). Try again in a moment.")
        }
        return .ready(LocalEngineAccess(vault: vault) { conflict in
            await session.noteChange()
            if conflict { await session.noteWriteConflict() }
        })
    }
}

/// A Finder-shown vault's engine, in the File Provider extension: requests over its service
/// (``VaultEngineService``), the connection kept and made again when it breaks. The extension is checked by its
/// signature before anything is sent. Nothing here reads the vault's files through their paths on this Mac.
nonisolated final class FinderEngineAccess: VaultEngineAccess, @unchecked Sendable {
    let uid: String
    /// An `NSXPCConnection` is safe from any thread; it isn't marked Sendable, so the lock holds it unchecked.
    private let connection = OSAllocatedUnfairLock<NSXPCConnection?>(uncheckedState: nil)

    init(uid: String) {
        self.uid = uid
    }

    deinit { connection.withLockUnchecked { $0?.invalidate() } }

    static let unreachable = "Finder shows this vault and Vaulthalla couldn't reach it there just now. Try again in a moment, or ask the person to stop showing it in Finder."

    func perform(_ request: EngineRequest) async throws(EngineOpFailure) -> EngineAnswer {
        let link: NSXPCConnection
        do { link = try await connect() } catch { throw .unavailable(Self.unreachable) }
        let data = VaultEngineService.encode(request)
        let answer: Data? = await withCheckedContinuation { done in
            let once = Mutex(false)
            let finish: @Sendable (Data?) -> Void = { value in
                if once.withLock({ let was = $0; $0 = true; return !was }) { done.resume(returning: value) }
            }
            let proxy = link.remoteObjectProxyWithErrorHandler { _ in finish(nil) } as? any VaultEngineXPC
            guard let proxy else { return finish(nil) }
            proxy.perform(data) { reply in finish(reply) }
        }
        guard let answer else {
            connection.withLockUnchecked { $0?.invalidate(); $0 = nil }
            throw .unavailable(Self.unreachable)
        }
        return try VaultEngineService.decode(answer).get()
    }

    private func connect() async throws -> NSXPCConnection {
        if let existing = connection.withLockUnchecked({ $0 }) { return existing }
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: DesktopVaultDomainID.prefix + uid),
                                          displayName: "")
        guard let manager = NSFileProviderManager(for: domain) else { throw CocoaError(.fileNoSuchFile) }
        let service = try await manager.service(named: NSFileProviderServiceName(VaultEngineService.name), for: .rootContainer)
        guard let service else { throw CocoaError(.featureUnsupported) }
        let made = try await service.fileProviderConnection()
        made.remoteObjectInterface = VaultEngineService.interface()
        if let requirement = VaultEngineService.requirement(for: VaultEngineService.extensionIdentifier) {
            made.setCodeSigningRequirement(requirement)
        } else {
            #if !DEBUG
            throw CocoaError(.featureUnsupported)
            #endif
        }
        let uid = uid
        made.invalidationHandler = { [weak self] in
            guard let self, self.uid == uid else { return }
            self.connection.withLockUnchecked { $0 = nil }
        }
        made.resume()
        connection.withLockUnchecked { $0 = made }
        return made
    }
}
