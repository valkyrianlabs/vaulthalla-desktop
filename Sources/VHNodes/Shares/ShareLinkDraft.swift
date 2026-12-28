public import Foundation
public import VHContract
import VHCore

/// A link as the share form holds it: a new one for an item, or one that exists being changed. It knows what to ask for
/// and what to send; what wasn't touched isn't sent. The node decides about every part of it.
public struct ShareLinkDraft: Hashable, Sendable {
    /// The file or folder a new link is for.
    public struct Item: Hashable, Sendable, Identifiable {
        public var id: Self { self }
        public var vaultID: Int64
        public var entryID: Int64
        public var path: String
        public var name: String
        public var isDirectory: Bool

        public init(vaultID: Int64, entryID: Int64, path: String, name: String, isDirectory: Bool) {
            self.vaultID = vaultID
            self.entryID = entryID
            self.path = path
            self.name = name
            self.isDirectory = isDirectory
        }
    }

    /// What the node takes: an older one refuses members it doesn't know, so they are left out there.
    public struct Abilities: Hashable, Sendable {
        /// Links have an address, the node's or a linked server's (`through`).
        public var addresses: Bool
        /// It keeps account of downloads and tells about them (`notify`).
        public var downloads: Bool

        public init(addresses: Bool = false, downloads: Bool = false) {
            self.addresses = addresses
            self.downloads = downloads
        }

        public init(_ node: NodeProtocol?) {
            addresses = node?.commands?.contains(WsCommand.shareThroughOptions.rawValue) == true
            downloads = node?.capabilities?.contains(WsCapability.shareTransfers.rawValue) == true
        }
    }

    public var gives: ShareGives {
        didSet { if gives != oldValue { roleID = nil } }
    }
    public var named: Bool
    public var emails: [String]
    public var label: String
    public var note: String
    public var expires: Date?
    public var maxDownloads: Int64?
    public var place: ShareLinkPlaces.Place
    public var tellMe: Bool
    /// A role picked by hand; nil is the one that fits ``gives``.
    public var roleID: Int64?

    /// The link that is changed; nil for a new one.
    public private(set) var link: WsModel.ShareLink?

    /// A new link: just the download for a file, a folder to look through. A linked server hands out downloads and
    /// nothing else, so that is what a link there starts as.
    public init(for item: Item, starting place: ShareLinkPlaces.Place = .init(), named: Bool = false, expires: Date?) {
        gives = item.isDirectory && place.serverID == nil ? .access : .download
        self.named = named
        emails = []
        label = item.name
        note = ""
        self.expires = expires
        maxDownloads = nil
        self.place = place
        tellMe = true
        roleID = nil
        link = nil
    }

    public init(changing link: WsModel.ShareLink) {
        gives = ShareGives(rawValue: link.linkType) ?? .access
        named = link.accessMode == WsModel.ShareLink.AccessMode.emailValidated
        emails = link.recipients?.compactMap(\.email) ?? []
        label = link.publicLabel ?? link.name ?? ""
        note = link.description ?? ""
        expires = Self.date(link.expiresAt)
        maxDownloads = link.maxDownloads
        place = .init(link.through)
        tellMe = link.notify ?? true
        roleID = nil
        self.link = link
    }

    // MARK: What it says

    public var trimmedLabel: String { label.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The place that counts: only a plain download can be given to a linked server.
    public var effectivePlace: ShareLinkPlaces.Place { gives == .download || place.serverID == nil ? place : .init() }

    /// It opens somewhere else than until now. That makes a new link: the one that is out stops working.
    public var moves: Bool { link.map { effectivePlace != .init($0.through) } ?? false }

    /// How many people are on an older link without their addresses, which the node didn't keep then. nil: it doesn't
    /// say who is on it at all.
    public var unnamed: Int? { link?.recipients.map { $0.count { $0.email == nil } } }

    private var wasNamed: Bool { link?.accessMode == WsModel.ShareLink.AccessMode.emailValidated }
    private var givesChanged: Bool { link.map { $0.linkType != gives.rawValue } ?? true }
    private var listChanged: Bool {
        !wasNamed || Set(emails) != Set(link?.recipients?.compactMap(\.email) ?? [])
    }
    private var roleNow: Int64? { link.flatMap { $0.vaultRoleID ?? $0.recipients?.first?.vaultRoleID } }
    private var roleChanged: Bool {
        guard link != nil else { return true }
        return givesChanged || named != wasNamed || (roleID != nil && roleID != roleNow)
    }

    /// The people on an older link stay on it as long as the list isn't touched.
    public var keepsUnnamed: Bool { named && wasNamed && !listChanged && (unnamed ?? 1) > 0 }

    /// What is still needed, in words; nil when it can be sent.
    public var missing: String? {
        if trimmedLabel.isEmpty { return "Give it a name." }
        guard named else { return nil }
        if keepsUnnamed {
            return roleChanged
                ? "Add the addresses again: they weren’t kept with this older link, and what people can do changes with it."
                : nil
        }
        return emails.isEmpty ? "Add at least one address." : nil
    }

    /// The role that goes with it: picked, else the one it has, else the seeded one that fits.
    public func role(among roles: [WsModel.VaultRole]?) -> Int64? {
        roleID ?? (givesChanged ? nil : roleNow) ?? roles?.first { $0.name == gives.roleName }?.id
    }

    // MARK: What is sent

    public func creating(_ item: Item, roles: [WsModel.VaultRole]?, on node: Abilities) -> Ws.Share.Link.Create.Payload {
        typealias Payload = Ws.Share.Link.Create.Payload
        let id = role(among: roles).map { Nullable.value($0) }
        // By name where the roles can't be read; the node finds it.
        let name: Nullable<String>? = id == nil ? .value(gives.roleName) : nil
        return Payload(
            vaultID: item.vaultID, rootEntryID: item.entryID, rootPath: item.path,
            targetType: item.isDirectory ? .directory : .file, linkType: .init(rawValue: gives.rawValue) ?? .download,
            accessMode: named ? .emailValidated : .public,
            allowedOps: .array(gives.operations(isDirectory: item.isDirectory).compactMap { .init(rawValue: $0) }),
            name: .value(trimmedLabel), publicLabel: .value(trimmedLabel), description: note.isEmpty ? nil : .value(note),
            expiresAt: expires.map { .value(.string($0.formatted(.iso8601))) } ?? .null,
            maxDownloads: limit.map { .value($0) }, duplicatePolicy: .value(.reject),
            through: node.addresses ? .value(.init(nodeID: Self.nullable(effectivePlace.serverID),
                                                   address: Self.nullable(effectivePlace.address))) : nil,
            notify: node.downloads ? tellMe : nil,
            publicRoleAssignment: .value(.init(vaultRoleID: id, vaultRoleName: name)),
            recipientRoleAssignments: .value(named ? emails.map {
                .init(email: $0, roleAssignment: .init(vaultRoleID: id, vaultRoleName: name))
            } : []))
    }

    /// Only what is different from the link; nil when nothing is.
    public func changing(roles: [WsModel.VaultRole]?, on node: Abilities) -> Ws.Share.Link.Update.Payload? {
        guard let link else { return nil }
        typealias Payload = Ws.Share.Link.Update.Payload
        var payload = Payload(id: link.id)
        if trimmedLabel != link.publicLabel ?? link.name ?? "" {
            payload.name = .value(trimmedLabel)
            payload.publicLabel = .value(trimmedLabel)
        }
        if note != link.description ?? "" { payload.description = note.isEmpty ? .null : .value(note) }
        if expires.map({ Int($0.timeIntervalSince1970) }) != Self.date(link.expiresAt).map({ Int($0.timeIntervalSince1970) }) {
            payload.expiresAt = expires.map { .value(.string($0.formatted(.iso8601))) } ?? .null
        }
        if limit != link.maxDownloads { payload.maxDownloads = limit.map { .value($0) } ?? .null }
        if givesChanged {
            let isDirectory = link.targetType == WsModel.ShareLink.TargetType.directory
            payload.linkType = Payload.LinkType(rawValue: gives.rawValue).map { .value($0) }
            payload.allowedOps = .value(.array(gives.operations(isDirectory: isDirectory).compactMap { .init(rawValue: $0) }))
        }
        if named != wasNamed { payload.accessMode = .value(named ? .emailValidated : .public) }
        let id = role(among: roles).map { Nullable.value($0) }
        let name: Nullable<String>? = id == nil ? .value(gives.roleName) : nil
        if roleChanged { payload.publicRoleAssignment = .value(.init(vaultRoleID: id, vaultRoleName: name)) }
        if named, roleChanged || listChanged, !keepsUnnamed {
            payload.recipientRoleAssignments = .value(emails.map {
                .init(email: $0, roleAssignment: .init(vaultRoleID: id, vaultRoleName: name))
            })
        } else if !named, wasNamed {
            payload.recipientRoleAssignments = .value([])
        }
        if node.addresses, moves {
            payload.through = .value(.init(nodeID: Self.nullable(effectivePlace.serverID),
                                           address: Self.nullable(effectivePlace.address)))
        }
        if node.downloads, tellMe != link.notify ?? true { payload.notify = tellMe }
        return payload == Payload(id: link.id) ? nil : payload
    }

    private var limit: Int64? { gives == .upload ? nil : maxDownloads }

    private static func nullable(_ text: String?) -> Nullable<String> { text.map { .value($0) } ?? .null }

    private static func date(_ iso: String?) -> Date? { iso.flatMap { try? Date($0, strategy: .iso8601) } }
}
