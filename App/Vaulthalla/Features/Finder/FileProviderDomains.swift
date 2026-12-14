import FileProvider
import Foundation
import VHCore
import VHFinder
import VHReplica

/// This app's File Provider domains through `NSFileProviderManager` (design/architecture.md §7, File Provider). The
/// system ties every domain to the extension embedded in the calling app, so this only works from Vaulthalla's own
/// executable. A new domain stays `userEnabled == false`, showing nothing, until the operator turns Vaulthalla on
/// under File Providers in System Settings once; no API can do that for them.
nonisolated struct FileProviderDomains: DomainRegistrar {
    func domains() async throws -> [DomainSnapshot] {
        try await NSFileProviderManager.domains().map(Self.snapshot)
    }

    func add(_ domain: VaultDomain) async throws {
        let made = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: domain.id.identifier),
                                        displayName: domain.displayName)
        // Deleting in Finder sends files to the server's trash and recovery, not a synced Trash (valkyrianlabs/vaulthalla-desktop#4).
        made.supportsSyncingTrash = false
        // A new domain starts from an empty replica: a database left by an earlier domain of the vault is stale.
        Self.deleteReplica(identifier: domain.id.identifier)
        try await NSFileProviderManager.add(made)
    }

    func remove(identifier: String) async throws {
        guard let domain = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == identifier })
        else { return }
        try await NSFileProviderManager.remove(domain)
        Self.deleteReplica(identifier: identifier)
    }

    /// Removes the domain the way failing closed needs (desktop#5): with `preservingUnsyncedChanges`, edits not yet
    /// uploaded are moved out of the domain first, and the URL says where; nil when there were none.
    func remove(identifier: String, preservingUnsyncedChanges: Bool) async throws -> URL? {
        guard let domain = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == identifier })
        else { return nil }
        let kept = try await NSFileProviderManager.remove(domain, mode: preservingUnsyncedChanges ? .preserveDirtyUserData
                                                                                                   : .removeAll)
        Self.deleteReplica(identifier: identifier)
        return kept
    }

    func removeKeepingUnsyncedChanges(identifier: String) async throws -> URL? {
        try await remove(identifier: identifier, preservingUnsyncedChanges: true)
    }

    /// The domain's pending set: items the system still has to sync. Only the first page is read (enough to say
    /// whether and roughly how many); no answer within two seconds is `.unknown`, never `.none`.
    func pendingChanges(identifier: String) async -> PendingChanges {
        guard let domain = try? await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == identifier }),
              let manager = NSFileProviderManager(for: domain)
        else { return .unknown }
        let enumerator = manager.enumeratorForPendingItems()
        defer { enumerator.invalidate() }
        let counter = PendingCounter()
        return await withCheckedContinuation { continuation in
            counter.start(continuation)
            enumerator.enumerateItems(for: counter,
                                      startingAt: NSFileProviderPage(rawValue: NSFileProviderPage.initialPageSortedByName as Data))
            Task {
                try? await Task.sleep(for: .seconds(2))
                counter.finish(nil)
            }
        }
    }

    func removeAll() async throws {
        let identifiers = try await NSFileProviderManager.domains().map(\.identifier.rawValue)
        try await NSFileProviderManager.removeAllDomains()
        identifiers.forEach(Self.deleteReplica)
    }

    /// Asks the extension to report the working set's changes (it lists the folders Finder enumerated again). The
    /// background agent will do this when the server reports changes (desktop#5); until then, a developer command.
    func signal(identifier: String) async throws {
        guard let domain = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == identifier }),
              let manager = NSFileProviderManager(for: domain)
        else { throw CocoaError(.fileNoSuchFile) }
        try await manager.signalEnumerator(for: .workingSet)
    }

    /// After this Mac passed `node`'s identity check: the node's domains try again. The extension reported a protected
    /// vault as not authenticated (Finder offered to open Vaulthalla), and the system waits for this signal; the
    /// extension shares this Mac's sign-in on the node, so the check covers it too.
    func signal(node: NodeID) async {
        guard let domains = try? await NSFileProviderManager.domains() else { return }
        for domain in domains where VaultDomainID(identifier: domain.identifier.rawValue)?.nodeID == node {
            try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
        }
    }

    /// The domain's replica database in the App Group container (``ReplicaLocation``): a cache the extension rebuilds,
    /// removed with its domain. Builds without the App Group have none here.
    private static func deleteReplica(identifier: String) {
        guard let container = RegistryEnvironment.current().groupContainer else { return }
        let store = ReplicaLocation.storeURL(domain: identifier, in: container)
        ReplicaStore.deleteFiles(at: store)
        PinStore.deleteFile(at: PinStore.url(forStore: store))
    }

    /// Where Finder shows the domain (`~/Library/CloudStorage/Vaulthalla-<name>`).
    func rootURL(identifier: String) async throws -> URL? {
        guard let domain = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == identifier }),
              let manager = NSFileProviderManager(for: domain)
        else { return nil }
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }

    private static func snapshot(_ domain: NSFileProviderDomain) -> DomainSnapshot {
        DomainSnapshot(identifier: domain.identifier.rawValue, displayName: domain.displayName,
                       userEnabled: domain.userEnabled, isDisconnected: domain.isDisconnected,
                       isHidden: domain.isHidden)
    }
}

/// Counts the first page of a pending-set enumeration and answers once: on the page, on an error, or on the timeout.
private nonisolated final class PendingCounter: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PendingChanges, Never>?
    private var count = 0

    func start(_ continuation: CheckedContinuation<PendingChanges, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func didEnumerate(_ updatedItems: [any NSFileProviderItemProtocol]) {
        lock.withLock { count += updatedItems.count }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        let total = lock.withLock { count }
        finish(total == 0 ? PendingChanges.none : .some(count: total, atLeast: nextPage != nil))
    }

    func finishEnumeratingWithError(_ error: any Error) {
        finish(.unknown)
    }

    /// The first answer wins; nil is the timeout.
    func finish(_ answer: PendingChanges?) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: answer ?? .unknown)
    }
}
