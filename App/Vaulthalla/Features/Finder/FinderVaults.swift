import AppKit
import FileProvider
import Foundation
import Observation
import UniformTypeIdentifiers
import VHCore
import VHFinder
import VHReplica

/// This Mac user's vaults in Finder (design/architecture.md §7): the File Provider domains the system reports, and the
/// selections still waiting behind the consent gate (``ConsentGate``). The system keeps the domains per macOS user, so
/// they are the state, read again whenever Desktop becomes active, a Finder surface appears, the system posts
/// `NSFileProviderDomainDidChange`, and after each change Desktop makes (``FinderLinkSync``). Only the waiting
/// selections and the ledger (which domains Desktop saw, to tell "removed outside Desktop" from "never added") are kept
/// here, in the app's defaults. Changes run one at a time: adding a domain twice would reset its replica.
@MainActor @Observable
final class FinderVaults {
    private(set) var domains: [DomainSnapshot] = []
    private(set) var pending: [VaultDomain] = []
    private(set) var ledger = FinderLinkLedger()
    private(set) var problem: String?
    private(set) var loaded = false
    /// The last read of the system's domains failed: `domains` is the read before it, not to be trusted.
    private(set) var readFailed = false
    /// What the background agent removed while Desktop may have been closed, and why.
    private(set) var removals: [RemovedDomain] = []
    /// The background agent as the Finder tab shows it: running, off in System Settings, not registered, or failed.
    private(set) var agentState: AgentState = .notNeeded

    @ObservationIgnored private let registrar = FileProviderDomains()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var signingOut = false
    @ObservationIgnored private var domainObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var refreshQueued = false
    private static let pendingKey = "finder.pendingDomains"
    private static let ledgerKey = "finder.linkLedger"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pending = defaults.data(forKey: Self.pendingKey)
            .flatMap { try? JSONDecoder().decode([VaultDomain].self, from: $0) } ?? []
        ledger = defaults.data(forKey: Self.ledgerKey)
            .flatMap { try? JSONDecoder().decode(FinderLinkLedger.self, from: $0) } ?? FinderLinkLedger()
    }

    /// The vault's place in Finder, as every surface shows it.
    func status(for id: VaultDomainID) -> FinderLinkStatus {
        guard loaded else { return .checking }
        if readFailed { return .unreadable }
        return FinderLinkStatus.resolve(id, domains: domains, pending: pending, ledger: ledger)
    }

    func snapshot(for id: VaultDomainID) -> DomainSnapshot? {
        domains.first { $0.identifier == id.identifier }
    }

    func isPending(_ id: VaultDomainID) -> Bool { pending.contains { $0.id == id } }

    func isShown(_ id: VaultDomainID) -> Bool { snapshot(for: id) != nil || isPending(id) }

    /// Domains exist and none is allowed: the operator still has to turn Vaulthalla on in System Settings.
    var awaitingApproval: Bool { ConsentGate.awaitingApproval(domains) }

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
        var next = ledger
        next.forget(node: node)
        setLedger(next)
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
            self.setLedger(FinderLinkLedger())
            do {
                try await self.registrar.removeAll()
            } catch {
                failure = error
            }
            await self.sync()
        }
        if let failure { throw failure }
    }

    /// Takes the vault out of Finder or drops its waiting selection. Downloaded copies go with the domain; changes that
    /// haven't uploaded are moved aside, and the returned URL says where (nil when there were none).
    @discardableResult
    func hide(_ id: VaultDomainID) async -> URL? {
        await remove(identifier: id.identifier)
    }

    @discardableResult
    func remove(identifier: String) async -> URL? {
        var kept: URL?
        await serially {
            self.setPending(self.pending.filter { $0.id.identifier != identifier })
            await self.change {
                var ledger = self.ledger
                // Forgotten even if the removal fails part way: a domain that did go isn't "removed outside".
                defer { self.setLedger(ledger) }
                kept = try await FinderLinkSync.remove(identifier: identifier, ledger: &ledger, registrar: self.registrar)
            }
        }
        return kept
    }

    /// The vault's changes that haven't reached the server, asked before Desktop removes it.
    func pendingChanges(_ id: VaultDomainID) async -> PendingChanges {
        guard snapshot(for: id) != nil else { return .none }
        return await registrar.pendingChanges(identifier: id.identifier)
    }

    /// The recovery for a domain stuck behind the consent gate or turned off outside Desktop: removed and added
    /// again, it comes up allowed.
    func addAgain(_ snapshot: DomainSnapshot) async {
        await serially {
            var ledger = self.ledger
            ledger.forget(snapshot.identifier)
            self.setLedger(ledger)
            await self.change { try await self.registrar.addAgain(snapshot) }
        }
    }

    /// Forgets that the vault was removed outside Desktop: it reads "Not in Finder" from then on.
    func dismissRemovedOutside(_ id: VaultDomainID) {
        var next = ledger
        next.forget(id.identifier)
        setLedger(next)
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

    /// Reads the system's domains and adds the waiting selections the gate admits. A failed addition no longer hides
    /// the domains that were read (it used to leave the previous read on screen, so a vault removed outside Desktop
    /// kept showing as in Finder for as long as a selection kept failing).
    private func sync() async {
        observeDomainChanges()
        let agentRemovals = BackgroundAgent.sharedDefaults.map { RemovalLog.read($0) } ?? []
        let read = await FinderLinkSync.run(pending: pending, ledger: ledger, agentRemovals: agentRemovals,
                                            admitting: !signingOut, registrar: registrar)
        if let current = read.domains {
            domains = current
            readFailed = false
            let failure = BackgroundAgent.update(hasDomains: !current.isEmpty)
            agentState = AgentRegistration.state(hasDomains: !current.isEmpty, status: BackgroundAgent.status,
                                                 failure: failure,
                                                 heartbeat: BackgroundAgent.sharedDefaults.flatMap(AgentHeartbeat.read),
                                                 now: .now)
            removals = agentRemovals
            setPending(read.pending)
            setLedger(read.ledger)
        } else {
            readFailed = true
        }
        problem = read.problem
        loaded = true
    }

    /// The system posts `NSFileProviderDomainDidChange` when any of the app's domains changes (removed or turned off in
    /// Finder or System Settings, among others), once the app has asked for its domains: each one reads them again.
    private func observeDomainChanges() {
        guard domainObserver == nil else { return }
        domainObserver = NotificationCenter.default.addObserver(forName: .fileProviderDomainDidChange, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.signingOut, !self.refreshQueued else { return }
                self.refreshQueued = true
                Task {
                    self.refreshQueued = false
                    await self.refresh()
                }
            }
        }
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

    private func setLedger(_ next: FinderLinkLedger) {
        guard next != ledger else { return }
        ledger = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.ledgerKey)
    }

    private func setPending(_ domains: [VaultDomain]) {
        guard domains != pending else { return }
        pending = domains
        defaults.set(try? JSONEncoder().encode(domains), forKey: Self.pendingKey)
    }
}
