import AppKit
import FileProvider
import Foundation
import VHReplica
import os
import UniformTypeIdentifiers
import VHCore
import VHFinder
import VHNodes
import VHVaultEngine

/// Vaulthalla's File Provider extension: one domain per vault the operator selects (valkyrianlabs/vaulthalla-desktop#1, #4).
///
/// A thin adapter (design/architecture.md §7): every call goes to the domain's ``FinderReplica``: a ``VaultReplica``
/// (VHFinder) for a vault on a server, or VHVault's ``EngineReplica`` for a Desktop-held vault (`desktop-<uid>`,
/// design/desktop-vaults.md). A server vault's replica (VHFinder, tested by
/// `swift test`), which reaches the node through a ``NodeLink`` as a read-only credential consumer (the registry in the
/// App Group container and the device key in the shared keychain group; it never takes the credential lease). The
/// server decides what the account may do; this maps its answers to File Provider items and errors.
///
/// - Enumeration: folders through `fs.dir.list`, the working set from the replica database; changes by listing the
///   enumerated folders again (no change journal yet, vaulthalla/server#259).
/// - Contents: `/download/content`, whole or in aligned extents with `If-Range` (`NSFileProviderPartialContentFetching`):
///   the replica's ``ExtentReader`` answers the system's page-sized faults with extents that grow while a file is read
///   in order, and reads the next one ahead.
/// - Writes: `PUT /upload/content` (`If-None-Match: *` to create, `If-Match` to replace; a conflict keeps the server's
///   version and uploads the local edit as a conflict copy), `fs.dir.create`, `fs.entry.rename`/`move`, and
///   `fs.entry.delete` (into the server's trash and recovery).
/// - Thumbnails: `/preview/batch` and `/preview` (`NSFileProviderThumbnailing`); for a Desktop-held vault, the ones this
///   Mac made and sealed, unless the person turned them off for it.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderPartialContentFetching,
    NSFileProviderThumbnailing, @unchecked Sendable
{
    let domain: NSFileProviderDomain
    private let context: ExtensionContext
    /// nil when the domain isn't a vault domain this build can serve (no App Group, a foreign identifier).
    private let replica: (any FinderReplica)?
    private let unavailable: FinderError?
    /// A Desktop-held vault's engine service for the app's AI-app tools (``VaultEngineServiceSource``); nil otherwise.
    private var engineService: VaultEngineServiceSource?
    private var engineHost: ExtensionEngineHost?

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        context = ExtensionContext()
        let identifier = domain.identifier.rawValue
        if let vault = VaultDomainID(identifier: identifier), context.registry != nil {
            do throws(FinderError) {
                let link = NodeLink(nodeID: vault.nodeID, reader: context.reader)
                replica = try VaultReplica(vaultID: vault.vaultID, link: link,
                                           storeURL: context.storeURL(for: identifier),
                                           macName: ExtensionContext.macName)
                unavailable = nil
            } catch {
                replica = nil
                unavailable = error
            }
        } else if let desktop = DesktopVaultDomainID(identifier: identifier) {
            // A Desktop-held vault: the engine, opened here (one process per vault; the state file is locked).
            let container = context.environment.groupContainer ?? URL.applicationSupportDirectory
            let host = ExtensionEngineHost(uid: desktop.vaultUid, container: container)
            let registry = DesktopVaultRegistry(container: container)
            let uid = desktop.vaultUid
            // Thumbnails as the person chose for this vault in the app (Off, or kept on this Mac), read at each use.
            replica = EngineReplica(host: host, numbersURL: registry.numbersURL(uid),
                                    makesThumbnails: { registry.makesThumbnails(uid) })
            unavailable = nil
            engineHost = host
        } else {
            replica = nil
            unavailable = .notAuthenticated(context.registry == nil
                ? "This build has no App Group, so it can't read Vaulthalla's nodes."
                : "\(identifier) isn't a Vaulthalla vault domain.")
        }
        super.init()
        if let engineHost {
            // A change made for an AI app through the app: Finder enumerates the working set's changes.
            engineService = VaultEngineServiceSource(host: engineHost) { [weak self] in self?.signalWorkingSet() }
        }
        let context = context
        ExtensionContext.log.notice(
            "started for domain \(identifier, privacy: .private) in \(context.registryDescription, privacy: .private)")
        Task {
            let readiness = await context.readiness(for: identifier)
            if readiness.isReady {
                ExtensionContext.log.notice("\(readiness.description, privacy: .private)")
            } else {
                ExtensionContext.log.error("\(readiness.description, privacy: .private)")
            }
        }
    }

    func invalidate() {
        ExtensionContext.log.info("invalidated for domain \(self.domain.identifier.rawValue, privacy: .private)")
        if let replica { Task { await replica.close() } }
    }

    // MARK: - Plumbing

    private func serving() throws(FinderError) -> any FinderReplica {
        guard let replica else { throw unavailable ?? .notAuthenticated("The domain can't be served.") }
        return replica
    }

    private var manager: NSFileProviderManager? { NSFileProviderManager(for: domain) }

    /// A directory on the replica's volume for downloads the system then clones.
    private func temporaryDirectory() throws(FinderError) -> URL {
        do {
            guard let url = try manager?.temporaryDirectoryURL() else { throw CocoaError(.fileNoSuchFile) }
            return url
        } catch {
            throw .transient("No temporary directory for the domain (\(error.localizedDescription)).")
        }
    }

    /// Asks the system to enumerate the working set's changes: after a write that made more than the item the system
    /// asked for (a conflict copy).
    private func signalWorkingSet() {
        manager?.signalEnumerator(for: .workingSet) { error in
            if let error { ExtensionContext.log.error("signal failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private static func itemID(_ identifier: NSFileProviderItemIdentifier) throws(FinderError) -> FinderItemID {
        guard let id = FinderItemID(rawValue: identifier.rawValue) else { throw .noSuchItem }
        return id
    }

    private static func version(_ version: NSFileProviderItemVersion) -> FinderItemVersion {
        FinderItemVersion(content: version.contentVersion, metadata: version.metadataVersion)
    }

    // MARK: - Items

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void) -> Progress {
        let reply = Reply(completionHandler)
        let task = Task {
            do throws(FinderError) {
                let replica = try serving()
                let item = try await replica.item(try Self.itemID(identifier))
                reply.call(await replica.present(item), nil)
            } catch {
                reply.call(nil, error.nsError)
            }
        }
        return progress(for: task)
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest)
        throws -> NSFileProviderEnumerator
    {
        let replica: any FinderReplica
        do {
            replica = try serving()
        } catch {
            throw error.nsError
        }
        switch FinderItemID(rawValue: containerItemIdentifier.rawValue) {
        case .workingSet: return WorkingSetEnumerator(replica: replica)
        case .trash: return EmptyEnumerator()
        case .some(let id): return ContainerEnumerator(replica: replica, container: id)
        case nil: throw FinderError.noSuchItem.nsError
        }
    }

    // MARK: - Contents

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void) -> Progress {
        let reply = Reply(completionHandler)
        let task = Task {
            do throws(FinderError) {
                let replica = try serving()
                let (url, item) = try await replica.fetch(try Self.itemID(itemIdentifier),
                                                          into: try temporaryDirectory())
                reply.call(url, await replica.present(item), nil)
            } catch {
                reply.call(nil, nil, error.nsError)
            }
        }
        return progress(for: task)
    }

    func fetchPartialContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion,
                              request: NSFileProviderRequest, minimalRange requestedRange: NSRange,
                              aligningTo alignment: Int, options: NSFileProviderFetchContentsOptions,
                              completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange,
                                                            NSFileProviderMaterializationFlags, (any Error)?) -> Void)
        -> Progress
    {
        let reply = Reply(completionHandler)
        let version = Self.version(requestedVersion)
        let strict = options.contains(.strictVersioning)
        let minimal = Int64(requestedRange.location)..<Int64(requestedRange.location + requestedRange.length)
        let task = Task {
            do throws(FinderError) {
                let replica = try serving()
                let fetched = try await replica.fetchRange(try Self.itemID(itemIdentifier), version: version,
                                                           minimal: minimal, alignment: Int64(alignment),
                                                           strict: strict, into: try temporaryDirectory())
                let range = NSRange(location: Int(fetched.range.lowerBound), length: Int(fetched.range.count))
                reply.call(fetched.url, await replica.present(fetched.item), range, [], nil)
            } catch {
                reply.call(nil, nil, NSRange(location: 0, length: 0), [], error.nsError)
            }
        }
        return progress(for: task)
    }

    // MARK: - Writes

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void)
        -> Progress
    {
        let reply = Reply(completionHandler)
        let kind: FinderItemKind = if itemTemplate.contentType?.conforms(to: .symbolicLink) == true {
            .symlink
        } else if itemTemplate.contentType?.conforms(to: .folder) == true
                    || itemTemplate.contentType?.conforms(to: .directory) == true {
            .directory
        } else {
            .file
        }
        let name = itemTemplate.filename
        let parent = itemTemplate.parentItemIdentifier
        let contents = fields.contains(.contents) ? url : nil
        let mayExist = options.contains(.mayAlreadyExist)
        let task = Task {
            do throws(FinderError) {
                let replica = try serving()
                let template = FinderTemplate(name: name, parent: try Self.itemID(parent), kind: kind)
                let made = try await replica.create(template, contents: contents, mayAlreadyExist: mayExist)
                reply.call(await replica.present(made), [], false, nil)
            } catch {
                reply.call(nil, [], false, error.nsError)
            }
        }
        return progress(for: task)
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void)
        -> Progress
    {
        let reply = Reply(completionHandler)
        let identifier = item.itemIdentifier
        let base = Self.version(version)
        let name = changedFields.contains(.filename) ? item.filename : nil
        let parent = changedFields.contains(.parentItemIdentifier) ? item.parentItemIdentifier : nil
        let contents = changedFields.contains(.contents) ? newContents : nil
        let failOnConflict = options.contains(.failOnConflict)
        let task = Task {
            do throws(FinderError) {
                let replica = try serving()
                let changes = FinderChangeset(name: name, parent: try parent.map(Self.itemID), contents: contents)
                let done = try await replica.modify(try Self.itemID(identifier), base: base, changes: changes,
                                                    failOnConflict: failOnConflict)
                reply.call(await replica.present(done.item), [], done.fetchContents, nil)
                if done.conflictCopy != nil { signalWorkingSet() }
            } catch {
                reply.call(nil, [], false, error.nsError)
            }
        }
        return progress(for: task)
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        let reply = Reply(completionHandler)
        let base = Self.version(version)
        let recursive = options.contains(.recursive)
        let task = Task {
            do throws(FinderError) {
                let replica = try serving()
                try await replica.delete(try Self.itemID(identifier), base: base, recursive: recursive)
                reply.call(nil)
            } catch {
                reply.call(error.nsError)
            }
        }
        return progress(for: task)
    }

    // MARK: - Thumbnails

    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, (any Error)?) -> Void,
                         completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        let each = Reply(perThumbnailCompletionHandler)
        let done = Reply(completionHandler)
        // Points to pixels for a Retina display; the replica rounds up to one of the node's standard renders.
        let pixels = Int((max(size.width, size.height) * 2).rounded(.up))
        let ids = itemIdentifiers.map { ($0, FinderItemID(rawValue: $0.rawValue)) }
        let counter = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        let task = Task {
            do throws(FinderError) {
                let replica = try serving()
                for (identifier, id) in ids where id == nil {
                    each.call(identifier, nil, nil)
                    counter.completedUnitCount += 1
                }
                // No thumbnail is never an error: the file keeps its icon, and Finder shows no alert.
                await replica.thumbnails(for: ids.compactMap(\.1), size: pixels) { id, data, _ in
                    each.call(NSFileProviderItemIdentifier(id.rawValue), data, nil)
                    counter.completedUnitCount += 1
                }
                done.call(Task.isCancelled ? FinderError.cancelled.nsError : nil)
            } catch {
                done.call(error.nsError)
            }
        }
        counter.cancellationHandler = { task.cancel() }
        return counter
    }
}

// MARK: - Finder actions

/// Finder's context menu (desktop#35), declared under `NSExtensionFileProviderActions` in Info.plist: Keep Downloaded
/// and its reverse, and Open in Vaulthalla. Removing a download and downloading now are the system's own items.
extension FileProviderExtension: NSFileProviderCustomAction {
    static let keepDownloadedAction = "sh.vaulthalla.app.fileprovider.keepDownloaded"
    static let allowRemovingDownloadAction = "sh.vaulthalla.app.fileprovider.allowRemovingDownload"
    static let openInVaulthallaAction = "sh.vaulthalla.app.fileprovider.openInVaulthalla"

    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        let reply = Reply(completionHandler)
        let ids = itemIdentifiers.compactMap { FinderItemID(rawValue: $0.rawValue) }
        if actionIdentifier.rawValue == Self.openInVaulthallaAction {
            let vault = VaultDomainID(identifier: domain.identifier.rawValue)
            let task = Task {
                do throws(FinderError) {
                    try await openInVaulthalla(ids, vault: vault)
                    reply.call(nil)
                } catch {
                    reply.call(error.nsError)
                }
            }
            return progress(for: task)
        }
        let keep: Bool? = switch actionIdentifier.rawValue {
        case Self.keepDownloadedAction: true
        case Self.allowRemovingDownloadAction: false
        default: nil
        }
        let task = Task {
            do throws(FinderError) {
                guard let keep else { throw .transient("Unknown action \(actionIdentifier.rawValue).") }
                try await serving().keepDownloaded(ids, keep)
                // The items took a revision: the working set's changes carry their new content policy.
                signalWorkingSet()
                reply.call(nil)
            } catch {
                reply.call(error.nsError)
            }
        }
        return progress(for: task)
    }

    /// Open in Vaulthalla: a `vaulthalla://files` link to the items (``FilesLink``), opened with the app this
    /// extension is part of. The extension only hands over the place; the app decides what to show.
    private func openInVaulthalla(_ ids: [FinderItemID], vault: VaultDomainID?) async throws(FinderError) {
        let replica = try serving()
        guard let vault, replica.opensInFiles else {
            throw .cannotSynchronize("Desktop's Files doesn't show Desktop-held vaults.")
        }
        var items: [FinderItem] = []
        for id in ids.prefix(FilesLink.maxSelection) {
            items.append(try await replica.item(id))
        }
        guard let link = FilesLink(items: items, in: vault) else { throw .noSuchItem }
        try await ContainingApp.open(link.url)
    }
}

/// The app this extension is embedded in (`Vaulthalla.app/Contents/PlugIns/<extension>.appex`).
///
/// A sandboxed extension may ask Launch Services to open a URL (no entitlement: the same path as any sandboxed app's
/// `NSWorkspace.open`). It names its own containing app rather than letting the `vaulthalla:` scheme pick one, so a
/// second copy of Vaulthalla on the Mac never receives another copy's Finder items.
enum ContainingApp {
    /// nil when the extension isn't inside an app bundle (never in a built app).
    static var url: URL? {
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    @MainActor
    static func open(_ link: URL) async throws(FinderError) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let app = url {
            do {
                _ = try await NSWorkspace.shared.open([link], withApplicationAt: app, configuration: configuration)
                return
            } catch {
                ExtensionContext.log.error(
                    "opening the containing app failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        // The scheme's registered handler: Vaulthalla, wherever Launch Services found it.
        guard NSWorkspace.shared.open(link) else {
            throw .cannotSynchronize("macOS didn't open Vaulthalla. Open it from Applications and try again.")
        }
    }
}

// MARK: - Services

extension FileProviderExtension: NSFileProviderServicing {
    /// A Desktop-held vault's domain vends its engine service (the app's AI-app tools while Finder shows the vault); a
    /// server vault's domain vends nothing.
    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([any NSFileProviderServiceSource]?, (any Error)?) -> Void)
        -> Progress
    {
        completionHandler(engineService.map { [$0] } ?? [], nil)
        return Progress()
    }
}
