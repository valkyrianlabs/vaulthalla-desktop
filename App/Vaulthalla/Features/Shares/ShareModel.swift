import Foundation
import VHContract
import VHNodes

/// What the share screens know about links, as the web console words it (features/shares/shareMeta.ts, policy.ts).
/// Nothing here decides access: the daemon authorizes every create, change and use.
nonisolated enum ShareOperation: String, CaseIterable, Hashable, Sendable {
    case metadata, list, preview, download, upload, mkdir, overwrite

    /// Bit i of `allowed_ops` is the i-th operation in this order (the contract's bitmask).
    var bit: Int64 {
        switch self {
        case .metadata: 1 << 0
        case .list: 1 << 1
        case .preview: 1 << 2
        case .download: 1 << 3
        case .upload: 1 << 4
        case .mkdir: 1 << 5
        case .overwrite: 1 << 6
        }
    }

    var label: String {
        switch self {
        case .metadata: "details"
        case .list: "browse"
        case .preview: "preview"
        case .download: "download"
        case .upload: "upload"
        case .mkdir: "create folders"
        case .overwrite: "overwrite"
        }
    }

    static func decode(_ mask: Int64) -> [ShareOperation] {
        allCases.filter { mask & $0.bit != 0 }
    }

    /// "browse, preview, download"; details are implied and not listed.
    static func describe(_ mask: Int64) -> String {
        let list = decode(mask).filter { $0 != .metadata }
        return list.isEmpty ? "nothing" : list.map(\.label).joined(separator: ", ")
    }
}

/// Where a link stands. The daemon refuses a link that isn't active; the console only labels it.
nonisolated enum ShareState: String, Hashable, Sendable {
    case active, expired, disabled, revoked

    init(_ share: WsModel.ShareLink, now: Date = .now) {
        if share.revokedAt != nil {
            self = .revoked
        } else if share.disabledAt != nil {
            self = .disabled
        } else if let expires = Format.date(iso: share.expiresAt), expires < now {
            self = .expired
        } else {
            self = .active
        }
    }

    var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    var tone: StatusTone {
        switch self {
        case .active: .ok
        case .expired, .disabled: .warn
        case .revoked: .unknown
        }
    }
}

/// The operator's sharing switches (`settings.policy.get`). Until the policy loads, or when the daemon can't answer,
/// nothing is hidden: the daemon still refuses with a readable message.
nonisolated struct SharingPolicy: Equatable {
    var loaded: Bool
    var enabled: Bool
    /// The access modes a new link can use now, in the order the create sheet offers them.
    var modes: [Ws.Share.Link.Create.Payload.AccessMode]

    init(_ sharing: WsModel.SharingConfig?) {
        guard let sharing else {
            loaded = false
            enabled = true
            modes = [.public, .emailValidated]
            return
        }
        loaded = true
        enabled = sharing.enabled
        modes = []
        if sharing.enabled && sharing.enableAnonymous { modes.append(.public) }
        if sharing.enabled && sharing.enableEmailValidated { modes.append(.emailValidated) }
    }

    /// One line for the list when a kind of link is switched off, or nil when every kind works.
    var notice: String? {
        guard loaded else { return nil }
        if !enabled {
            return "Sharing is turned off on this node. Links can't be created or opened until an administrator turns it back on; existing links are kept."
        }
        if !modes.contains(.public) {
            return "Links that anyone can open are turned off on this node. Existing ones can't be opened until they are turned back on."
        }
        if !modes.contains(.emailValidated) {
            return "Links for named people are turned off on this node. Existing ones can't be opened until they are turned back on."
        }
        return nil
    }
}

extension Ws.Share.Link.List.Payload {
    /// The account's own links, in every vault.
    nonisolated static let mine = Self(limit: .value(500))
}

/// A link's address, shown once: when it's made or replaced. A node that knows its links' addresses says which one to
/// send; for an older one it's put together here from the path and the address the node's web console has.
nonisolated struct IssuedLink: Hashable, Sendable {
    var path: String
    var url: URL?
    /// What happens when somebody opens it.
    var sees = ""
    /// The node's remarks about it.
    var warnings: [String] = []
    /// Where it opens.
    var through = ShareLinkPlaces.Place()

    init(path: String, origin: String?) {
        self.path = path
        url = Self.url(path: path, origin: origin)
    }

    /// What Copy puts on the pasteboard.
    var text: String { url?.absoluteString ?? path }

    static func url(path: String, origin: String?) -> URL? {
        guard let origin = origin?.trimmingCharacters(in: .whitespaces), !origin.isEmpty,
              let base = URL(string: origin), let scheme = base.scheme, ["http", "https"].contains(scheme),
              base.host() != nil
        else { return nil }
        return URL(string: path, relativeTo: base)?.absoluteURL
    }
}

/// The end date the share sheets start with, as in the web console (web/src/features/shares/expiry.ts). Only the sheets
/// set it: a link made without a date never ends.
nonisolated enum ShareLinkEnd {
    static func suggested(from now: Date = .now) -> Date {
        Calendar.current.date(byAdding: .day, value: 30, to: now) ?? now
    }
}

/// For nodes that don't say a link's address. The plain download has one of its own, without a page. All of them need
/// the address of the node's web console; where nothing says it, the user's own answer is kept here.
nonisolated enum DirectDownloadLink {
    static func path(token: String) -> String { "/download/link?t=\(token)" }

    private static func key(_ node: String) -> String { "DirectDownloadOrigin.\(node)" }
    static func savedOrigin(node: String) -> String? { UserDefaults.standard.string(forKey: key(node)) }
    static func saveOrigin(_ origin: String?, node: String) { UserDefaults.standard.set(origin, forKey: key(node)) }

    /// "vault.example.com" as typed, as an origin; nil when it isn't one.
    static func origin(typed: String) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let full = text.contains("://") ? text : "https://\(text)"
        guard let url = IssuedLink.url(path: "/", origin: full) else { return nil }
        return String(url.absoluteString.dropLast())
    }

    enum Check: Equatable, Sendable {
        case works
        /// Something answered, but not with the file: an older node, or the wrong address.
        case refused(Int)
        case unreachable(String)
    }

    /// Asks for the file's headers only, which the node doesn't count as a download.
    static func check(_ url: URL) async -> Check {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .refused(0) }
            let sendsFile = http.value(forHTTPHeaderField: "Content-Disposition")?.hasPrefix("attachment") == true
            return http.statusCode == 200 && sendsFile ? .works : .refused(http.statusCode)
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }
}

/// One row of the share table.
nonisolated struct ShareRow: Identifiable, Hashable {
    var share: WsModel.ShareLink
    var vaultName: String
    var creatorName: String
    var state: ShareState

    var id: String { share.id }

    var title: String {
        for candidate in [share.publicLabel, share.name] {
            if let candidate, !candidate.trimmingCharacters(in: .whitespaces).isEmpty { return candidate }
        }
        let last = share.rootPath.split(separator: "/").last.map(String.init)
        return last ?? share.rootPath
    }

    /// What it shares: "/Reports/2026.pdf in Work", or the path alone when the vault's name isn't known.
    var place: String { vaultName.isEmpty ? share.rootPath : "\(share.rootPath) in \(vaultName)" }
    var isDirectory: Bool { share.targetType == WsModel.ShareLink.TargetType.directory }
    var gives: ShareGives? { ShareGives(rawValue: share.linkType) }
    var kindTitle: String { gives?.title(isDirectory: isDirectory) ?? Format.words(share.linkType) }
    var accessTitle: String { ShareRecipients.summary(of: share) }
    var operations: String { ShareOperation.describe(share.allowedOps) }
    /// What is wrong with where it opens, in a few words. An ended link doesn't open anyway.
    var trouble: String? { state == .active ? share.through?.state : nil }
    var opensNowhere: Bool { state == .active && share.through?.opensNowhere == true }
    /// The last download that the linked server it opens at had no room for (its quota for links).
    var refused: WsModel.ShareRefusal? { share.transfers?.refused }
    var serverName: String { share.through.flatMap { $0.nodeID == nil ? nil : $0.name } ?? "the server it opens at" }
    var isDownloading: Bool { share.transfers.map { $0.running > 0 } ?? false }

    var downloads: String {
        if let limit = share.maxDownloads { return "\(share.downloadCount.formatted()) of \(limit.formatted())" }
        return share.downloadCount.formatted()
    }

    var downloadsAtLimit: Bool {
        guard let limit = share.maxDownloads else { return false }
        return share.downloadCount >= limit
    }

    // Sort keys.
    var sortTitle: String { title.lowercased() }
    var sortVault: String { vaultName.lowercased() }
    var sortKind: String { kindTitle }
    var sortState: String { state.rawValue }
    /// No expiry sorts after every date.
    var sortExpires: String { share.expiresAt ?? "~" }
    var sortDownloads: Int64 { share.downloadCount }
    /// Never used sorts first.
    var sortLastAccess: String { share.lastAccessedAt ?? "" }
    var sortCreated: String { share.createdAt }

    var searchText: String {
        [title, share.rootPath, vaultName, creatorName, kindTitle, accessTitle, share.description ?? ""]
            .joined(separator: " ").lowercased()
    }
}
