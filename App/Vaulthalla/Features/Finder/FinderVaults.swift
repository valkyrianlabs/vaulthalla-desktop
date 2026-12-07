import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import VHCore
import VHFinder

/// This Mac user's vaults in Finder (design/architecture.md §7): the File Provider domains the system reports, and the
/// selections still waiting behind the consent gate (``ConsentGate``). The system keeps the domains per macOS user, so
/// they are the state; only the waiting selections are kept here, in the app's defaults. Changes run one at a time:
/// adding a domain twice would reset its replica.
@MainActor @Observable
final class FinderVaults {
    private(set) var domains: [DomainSnapshot] = []
    private(set) var pending: [VaultDomain] = []
    private(set) var problem: String?
    private(set) var loaded = false
    /// What the background agent removed while Desktop may have been closed, and why.
    private(set) var removals: [RemovedDomain] = []
    /// The background agent as the Finder tab shows it: running, off in System Settings, not registered, or failed.
    private(set) var agentState: AgentState = .notNeeded

    @ObservationIgnored private let registrar = FileProviderDomains()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var signingOut = false
    private static let pendingKey = "finder.pendingDomains"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pending = defaults.data(forKey: Self.pendingKey)
            .flatMap { try? JSONDecoder().decode([VaultDomain].self, from: $0) } ?? []
    }

    func snapshot(for id: VaultDomainID) -> DomainSnapshot? {
        domains.first { $0.identifier == id.identifier }
    }

    func isPending(_ id: VaultDomainID) -> Bool { pending.contains { $0.id == id } }

    func isShown(_ id: VaultDomainID) -> Bool { snapshot(for: id) != nil || isPending(id) }

    /// Domains exist and none is allowed: the operator still has to turn Vaulthalla on in System Settings.
    var awaitingApproval: Bool { ConsentGate.awaitingApproval(domains) }

    func isStuck(_ snapshot: DomainSnapshot) -> Bool {
        ConsentGate.stuck(domains).contains { $0.identifier == snapshot.identifier }
    }

    /// Reads the domains and adds the waiting selections the gate admits now.
    func refresh() async {
        await serially { await self.sync() }
    }

    /// Shows `domain` in Finder: added now, or once Vaulthalla is on in System Settings.
    func show(_ domain: VaultDomain) async {
        await serially {
            guard !self.signingOut, !self.isShown(domain.id) else { return }
            self.setPending(self.pending + [domain])
            await self.sync()
        }
    }

    func forgetSelections(for node: NodeID) {
        setPending(pending.filter { $0.id.nodeID != node })
    }

    /// Keep the shared in-memory selections in step with sign-out so a refresh cannot add them again.
    func beginSignOut() -> Bool {
        guard !signingOut else { return false }
        signingOut = true
        return true
    }

    func endSignOut() {
        signingOut = false
    }

    func removeAllForSignOut() async throws {
        var failure: (any Error)?
        await serially {
            self.setPending([])
            do {
                try await self.registrar.removeAll()
            } catch {
                failure = error
            }
            await self.sync()
        }
        if let failure { throw failure }
    }

    /// Takes the vault out of Finder (its downloaded copies go with the domain) or drops its waiting selection.
    func hide(_ id: VaultDomainID) async {
        await remove(identifier: id.identifier)
    }

    func remove(identifier: String) async {
        await serially {
            self.setPending(self.pending.filter { $0.id.identifier != identifier })
            await self.change { try await self.registrar.remove(identifier: identifier) }
        }
    }

    /// The recovery for a domain stuck behind the consent gate: removed and added again, it comes up allowed.
    func addAgain(_ snapshot: DomainSnapshot) async {
        await serially {
            await self.change { try await self.registrar.addAgain(snapshot) }
        }
    }

    func dismissRemovals() {
        if let defaults = BackgroundAgent.sharedDefaults { RemovalLog.clear(defaults) }
        removals = []
    }

    /// At launch: the agent runs while any vault is in Finder (it may have been unregistered by an older build).
    static func updateAgent() async {
        guard let current = try? await FileProviderDomains().domains() else { return }
        BackgroundAgent.update(hasDomains: !current.isEmpty)
    }

    static func openApprovalSettings() {
        if !NSWorkspace.shared.open(FileProviderSettings.fileProvidersURL) {
            NSWorkspace.shared.open(FileProviderSettings.loginItemsURL)
        }
    }

    /// A Favorites drag needs the real Finder folder after the system has made the domain active.
    func folderURL(_ id: VaultDomainID) async -> URL? {
        guard snapshot(for: id)?.state == .active,
              let url = try? await registrar.rootURL(identifier: id.identifier),
              snapshot(for: id)?.state == .active else { return nil }
        return url
    }

    /// Opens the vault's folder (`~/Library/CloudStorage/Vaulthalla-<name>`) in Finder.
    func open(_ id: VaultDomainID) async {
        do {
            guard let url = try await registrar.rootURL(identifier: id.identifier) else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            NSWorkspace.shared.open(url)
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Asks where to put a Finder alias of the vault's folder and makes it (desktop#35): an alias to the real
    /// CloudStorage root, which Finder resolves like any other.
    func makeAlias(_ id: VaultDomainID, name: String) async {
        do {
            guard let root = try await registrar.rootURL(identifier: id.identifier) else { return }
            let panel = NSSavePanel()
            panel.title = "Make Alias"
            panel.nameFieldStringValue = name
            panel.directoryURL = .desktopDirectory
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            try Self.writeAlias(to: root, at: destination)
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A drag of the vault into Finder: an alias file Finder copies to where it's dropped.
    func aliasProvider(_ id: VaultDomainID, name: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        let registrar = registrar
        provider.registerFileRepresentation(forTypeIdentifier: UTType.aliasFile.identifier, fileOptions: [],
                                            visibility: .all) { completion in
            Task {
                do {
                    guard let root = try await registrar.rootURL(identifier: id.identifier) else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let alias = directory.appending(path: name)
                    try Self.writeAlias(to: root, at: alias)
                    completion(alias, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }

    private nonisolated static func writeAlias(to target: URL, at destination: URL) throws {
        let scoped = target.startAccessingSecurityScopedResource()
        defer { if scoped { target.stopAccessingSecurityScopedResource() } }
        let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil,
                                               relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: destination)
    }

    private func sync() async {
        do {
            var current = try await registrar.domains()
            // Twice at most: a first domain that starts allowed (the switch was on already) admits the rest at once.
            for _ in 0..<2 {
                guard !signingOut else { break }
                let admitted = ConsentGate.admit(pending, existing: current)
                guard !admitted.isEmpty else { break }
                for domain in admitted {
                    guard !signingOut, isPending(domain.id) else { continue }
                    try await registrar.add(domain)
                }
                current = try await registrar.domains()
            }
            domains = current
            let failure = BackgroundAgent.update(hasDomains: !current.isEmpty)
            agentState = AgentRegistration.state(hasDomains: !current.isEmpty, status: BackgroundAgent.status,
                                                 failure: failure,
                                                 heartbeat: BackgroundAgent.sharedDefaults.flatMap(AgentHeartbeat.read),
                                                 now: .now)
            if let defaults = BackgroundAgent.sharedDefaults { removals = RemovalLog.read(defaults) }
            setPending(pending.filter { waiting in !current.contains { $0.identifier == waiting.id.identifier } })
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        loaded = true
    }

    /// Runs `body`, then reads the domains again; a failure of `body` stays the problem shown.
    private func change(_ body: () async throws -> Void) async {
        var failure: String?
        do { try await body() } catch { failure = error.localizedDescription }
        await sync()
        if let failure { problem = failure }
    }

    private func serially(_ body: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let next = Task { @MainActor in
            await previous?.value
            await body()
        }
        tail = next
        await next.value
    }

    private func setPending(_ domains: [VaultDomain]) {
        guard domains != pending else { return }
        pending = domains
        defaults.set(try? JSONEncoder().encode(domains), forKey: Self.pendingKey)
    }
}
