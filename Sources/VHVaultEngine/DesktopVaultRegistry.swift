public import Foundation
public import VHVaultKeys

// MARK: - what this Mac knows about its vaults

/// Where this Mac keeps previews (thumbnails) of a Desktop-held vault's files: the person's choice per vault
/// (desktop#153), a preference of this Mac kept in its own record, never vault metadata and never uploaded.
public enum DesktopVaultThumbnails: String, Codable, Sendable, Hashable {
    /// None made, kept or served; the vault's thumbnails on this Mac are deleted.
    case off
    /// Made on this Mac from the files it has in hand, sealed with the vault's key, kept on this Mac only (the default).
    case thisMac
    // Not built: kept with the vault as well (in the bucket, or on the server hosting it), which needs a vault format
    // revision (design/desktop-vaults.md, "Thumbnails").

    public static let `default`: Self = .thisMac

    /// Whether this Mac makes, keeps and serves thumbnails of the vault's files.
    public var madeOnThisMac: Bool { self != .off }

    /// A value this build doesn't know (written by a later one) reads as the default, so the record still loads.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .default
    }
}

/// Where the person saved a vault's recovery kit (a vault whose custodian is a per-vault recovery kit), confirmed
/// before anything of the vault was stored. Said where the vault is listed; never the kit itself.
public enum DesktopVaultKitPlace: String, Codable, Sendable, Hashable {
    /// Saved to 1Password as its own item, read back before it counted.
    case onePassword
    /// Saved as a file by the person, read back and checked before it counted.
    case file

    /// A value this build doesn't know (written by a later one) reads as a file the person keeps.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .file
    }
}

/// A Desktop-held vault this Mac holds or held: its uid, its name, and how far its creation got. Names and uids only
/// (the state file beside it holds the tree in plaintext too, under the system's data protection); no key.
public struct DesktopVaultRecord: Codable, Sendable, Hashable, Identifiable {
    public enum Hold: String, Codable, Sendable { case holding, released }

    public var uid: String
    public var name: String
    public var createdAt: Date
    /// The first root is in the bucket. Until then an open may still create the vault (the bucket was not ready yet).
    public var published: Bool
    /// Placed on this Mac from another (the keys came from the account key's envelopes).
    public var adopted: Bool
    public var hold: Hold
    /// The engine's node id for this Mac (its cloud installation id), recorded so the File Provider extension, which
    /// can't read the cloud link, opens the vault as the same writer. nil in records written before it existed.
    public var nodeID: String?
    /// The account key generation the vault's sealed label (its name, for the portal and other installations) was last
    /// sent to the cloud for; nil until one was (it is sent again after a rename or an account key rotation).
    public var labelGeneration: UInt32?
    /// The person's thumbnail choice for this vault on this Mac; nil: never chosen (``DesktopVaultThumbnails/default``).
    public var thumbnails: DesktopVaultThumbnails?
    /// How the vault is kept (its backing and recovery custodian, ``DesktopVaults``' keepings); nil for the keeping of
    /// records that name none (Vaulthalla Cloud managed storage and the account recovery key, as every record written
    /// before the choice existed).
    public var keeping: String?
    /// The vault's storage keeps immutable objects (the person's own bucket, checked for create-only writes before it
    /// was used): the File Provider extension opens it the same way. nil: the provider-versioned layout.
    public var immutableStore: Bool?
    /// Where the person saved the vault's recovery kit, for a vault a recovery kit covers; nil otherwise.
    public var kitSavedIn: DesktopVaultKitPlace?
    /// The KEV1 envelope of the new vault's first key version, for a vault whose custodian's envelopes live only in the
    /// vault's own storage (a recovery kit): ciphertext wrapped to the kit, never the key, the seed or the kit. Kept here
    /// from the moment it is made until the engine added the key and the envelope was read back from the storage, so a
    /// creation that stops anywhere is finished by the next open from it; nil after, and for every other vault. While it
    /// is set the creation isn't finished: the kit doesn't cover the vault yet.
    public var pendingEnvelope: Data?

    public init(uid: String, name: String, createdAt: Date, published: Bool, adopted: Bool, hold: Hold, nodeID: String? = nil,
                labelGeneration: UInt32? = nil, thumbnails: DesktopVaultThumbnails? = nil, keeping: String? = nil,
                immutableStore: Bool? = nil, kitSavedIn: DesktopVaultKitPlace? = nil, pendingEnvelope: Data? = nil) {
        self.uid = uid
        self.name = name
        self.createdAt = createdAt
        self.published = published
        self.adopted = adopted
        self.hold = hold
        self.nodeID = nodeID
        self.labelGeneration = labelGeneration
        self.thumbnails = thumbnails
        self.keeping = keeping
        self.immutableStore = immutableStore
        self.kitSavedIn = kitSavedIn
        self.pendingEnvelope = pendingEnvelope
    }

    public var id: String { uid }

    /// The vault's creation isn't finished: its first key's envelope isn't confirmed in its storage yet.
    public var creationUnfinished: Bool { pendingEnvelope != nil }

    /// Where this Mac keeps the vault's thumbnails, the default when never chosen.
    public var thumbnailChoice: DesktopVaultThumbnails { thumbnails ?? .default }
}

/// `<container>/FileProvider/desktop-vaults.json`: the records, written atomically. The container is the App Group's
/// (the File Provider extension's), else Application Support in a build without the group.
public struct DesktopVaultRegistry: Sendable {
    public let container: URL

    public init(container: URL) { self.container = container }

    public var directory: URL { container.appending(path: "FileProvider", directoryHint: .isDirectory) }
    var url: URL { directory.appending(path: "desktop-vaults.json", directoryHint: .notDirectory) }

    /// The engine's state file for `uid` (`FileStateBlob`), beside the server vaults' replica databases.
    public func stateURL(_ uid: String) -> URL { directory.appending(path: "desktop-\(uid).vlvfstate", directoryHint: .notDirectory) }
    /// Where streamed uploads gather their sealed bytes.
    public func scratchURL(_ uid: String) -> URL { directory.appending(path: "desktop-\(uid).uploads", directoryHint: .isDirectory) }
    /// The File Provider identifiers of the vault's entries (``EntryNumbers``).
    public func numbersURL(_ uid: String) -> URL { directory.appending(path: "desktop-\(uid).ids", directoryHint: .notDirectory) }
    /// This Mac's sealed thumbnails of the vault's files (``ThumbnailCache``): `desktop-<uid>.thumbnails`, where the
    /// File Provider extension's replica keeps them beside the numbers.
    public func thumbnailsURL(_ uid: String) -> URL { EngineReplica.thumbnailDirectory(beside: numbersURL(uid)) }

    /// Whether this Mac makes, keeps and serves thumbnails of `uid`'s files now: it holds the vault and the person didn't
    /// turn them off. Read again at each use (the File Provider extension's process outlives a change in the app).
    public func makesThumbnails(_ uid: String) -> Bool {
        guard let record = try? record(uid), record.hold == .holding else { return false }
        return record.thumbnailChoice.madeOnThisMac
    }

    /// Records the person's thumbnail choice for `uid`; turning them off deletes the ones kept, after the choice is
    /// recorded (so a thumbnail the extension finishes meanwhile sees it and is deleted too, never kept while off).
    public func setThumbnails(_ uid: String, _ choice: DesktopVaultThumbnails) throws {
        guard var record = try record(uid) else { throw CocoaError(.fileNoSuchFile) }
        record.thumbnails = choice
        try save(record)
        if !choice.madeOnThisMac { removeThumbnails(uid) }
    }

    /// Deletes this Mac's thumbnails of `uid`'s files (the folder and everything in it).
    public func removeThumbnails(_ uid: String) {
        try? FileManager.default.removeItem(at: thumbnailsURL(uid))
    }

    public func load() throws -> [DesktopVaultRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return try d.decode([DesktopVaultRecord].self, from: data)
    }

    public func record(_ uid: String) throws -> DesktopVaultRecord? { try load().first { $0.uid == uid } }

    public func save(_ record: DesktopVaultRecord) throws {
        var all = try load().filter { $0.uid != record.uid }
        all.append(record)
        try write(all)
    }

    /// Forgets `uid`'s record and this Mac's files of it (its state, uploads, entry numbers and thumbnails): only for a
    /// creation discarded before anything of it was stored.
    public func remove(_ uid: String) throws {
        let all = try load()
        if all.contains(where: { $0.uid == uid }) { try write(all.filter { $0.uid != uid }) }
        for url in [stateURL(uid), URL(filePath: stateURL(uid).path(percentEncoded: false) + ".lock"), scratchURL(uid),
                    numbersURL(uid), thumbnailsURL(uid)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func write(_ all: [DesktopVaultRecord]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        try e.encode(all.sorted { $0.createdAt < $1.createdAt }).write(to: url, options: [.atomic])
    }
}

/// The engine's keys from the keychain (``VaultKeyStore``): copied into the library's buffer for each lookup.
public struct KeychainVaultKeys: VaultKeySource {
    let store: VaultKeyStore
    let uid: String

    public init(store: VaultKeyStore, uid: String) {
        self.store = store
        self.uid = uid
    }

    public func currentVersion() throws -> UInt32 {
        guard let held = try store.versions(uid) else { throw VaultError(local: "no_vault_key", "This Mac holds no key of this vault.") }
        return held.current
    }

    public func copyKey(version: UInt32, into buffer: UnsafeMutableRawBufferPointer) throws -> Bool {
        try store.withKey(uid, version: version) { raw in
            guard buffer.count >= raw.count else { return false }
            buffer.copyMemory(from: raw)
            return true
        } ?? false
    }
}

