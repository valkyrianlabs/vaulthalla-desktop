public import Foundation
import VHCore
public import VHNodes
public import VHReplica

/// A `vaulthalla://files?node=<id>&vault=<id>&folder=<path>&select=<name>…` link: a place in Desktop's Files, what
/// Finder's **Open in Vaulthalla** opens (desktop#35). The File Provider extension builds it from the selected items
/// (``init(items:in:)``) and opens it with the app that contains it; the app follows it (``FilesLinkResolver``).
///
/// Untrusted input: any page or app can open a URL. It names a node, a vault, a folder and names in that folder, all
/// identifiers this Mac already knows, and carries nothing secret. Following it only navigates the window: it never
/// pairs, unlocks, changes or downloads anything, and a protected vault still asks for its identity check.
public struct FilesLink: Hashable, Sendable {
    /// The node and the vault, as the vault's File Provider domain names them.
    public var vault: VaultDomainID
    /// The folder to open.
    public var folder: VaultPath
    /// Entries of ``folder`` to select, by name, in order, without duplicates (at most ``maxSelection``).
    public var selection: [String]

    public static let scheme = "vaulthalla"
    public static let host = "files"
    /// Longer links are refused unread.
    public static let maxLength = 32_768
    /// A folder path longer than this (UTF-8 bytes) is refused: the node's own limit.
    public static let maxPathBytes = 4096
    /// Names past this many are dropped when building and refused when parsing.
    public static let maxSelection = 64

    public enum Problem: Error, Hashable, Sendable, CustomStringConvertible {
        /// Not a `vaulthalla://files` link.
        case notAFilesLink
        case tooLong
        /// A parameter that may appear once appears twice: ambiguous, so refused.
        case duplicateParameter(String)
        case malformedNode
        case malformedVault
        case malformedFolder
        case malformedName
        case tooManyItems

        public var description: String {
            switch self {
            case .notAFilesLink: "This isn't a link to a place in Vaulthalla."
            case .tooLong: "This link is too long to be one Vaulthalla made."
            case .duplicateParameter(let name): "This link names its \(name) twice."
            case .malformedNode: "This link's node isn't valid."
            case .malformedVault: "This link's vault isn't valid."
            case .malformedFolder: "This link's folder isn't a valid vault path."
            case .malformedName: "This link names an item that isn't a valid file name."
            case .tooManyItems: "This link names more items than Vaulthalla selects at once."
            }
        }
    }

    /// `selection` keeps its order; duplicates and names past ``maxSelection`` are dropped.
    public init(vault: VaultDomainID, folder: VaultPath, selection: [String] = []) {
        self.vault = vault
        self.folder = folder
        var seen: Set<String> = []
        self.selection = Array(selection.filter { seen.insert($0).inserted }.prefix(Self.maxSelection))
    }

    /// Whether `url` is meant to be a files link (whether or not it parses): the app sends it here, not to pairing.
    public static func claims(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host()?.lowercased() == host
    }

    // MARK: - Building (the extension)

    /// The place Finder's selection opens to: a folder alone opens it; anything else opens the first item's folder
    /// with the items selected there. Items in other folders than the first item's are left out (a Finder selection
    /// is in one folder anyway). nil when nothing is selected.
    public init?(items: [FinderItem], in vault: VaultDomainID) {
        guard let first = items.first else { return nil }
        let firstPath = VaultPath(normalizing: first.path)
        if items.count == 1, first.kind == .directory || first.isRoot || firstPath.isRoot {
            self.init(vault: vault, folder: firstPath)
            return
        }
        let folder = firstPath.parent
        let names = items.compactMap { item -> String? in
            let path = VaultPath(normalizing: item.path)
            return !path.isRoot && path.parent == folder ? path.name : nil
        }
        self.init(vault: vault, folder: folder, selection: names)
    }

    /// The link as a URL. Values are percent-encoded beyond what `URLComponents` does, so `&`, `=`, `+` and `#` in a
    /// name survive any reader.
    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        var items = [URLQueryItem(name: "node", value: vault.nodeID.rawValue),
                     URLQueryItem(name: "vault", value: String(vault.vaultID)),
                     URLQueryItem(name: "folder", value: folder.rawValue)]
        items += selection.map { URLQueryItem(name: "select", value: $0) }
        components.percentEncodedQueryItems = items.map {
            URLQueryItem(name: $0.name, value: $0.value?.addingPercentEncoding(withAllowedCharacters: Self.unreserved))
        }
        // Every part is ASCII and encoded: this can't fail.
        return components.url ?? URL(string: "\(Self.scheme)://\(Self.host)")!
    }

    /// RFC 3986 unreserved characters, plus `/` (paths read better, and `/` means nothing in a query value).
    private static let unreserved = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")

    // MARK: - Parsing (the app)

    /// Parses `url`. Unknown parameters are ignored; nothing is normalized silently that could change the place it
    /// names (`.` and `..` components are refused, not dropped).
    public init(url: URL) throws(Problem) {
        guard url.absoluteString.utf8.count <= Self.maxLength else { throw .tooLong }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.scheme, components.host?.lowercased() == Self.host,
              components.path.isEmpty || components.path == "/", components.user == nil, components.password == nil,
              components.port == nil
        else { throw .notAFilesLink }

        var single: [String: String] = [:]
        var names: [String] = []
        for item in components.queryItems ?? [] {
            let name = item.name.lowercased()
            if name == "select" {
                guard names.count < Self.maxSelection else { throw .tooManyItems }
                let value = item.value ?? ""
                guard VaultPath.problem(withName: value) == nil else { throw .malformedName }
                names.append(value)
                continue
            }
            guard ["node", "vault", "folder"].contains(name) else { continue }
            guard single[name] == nil else { throw .duplicateParameter(name) }
            single[name] = item.value ?? ""
        }

        guard let vaultText = single["vault"], let vaultID = Int64(vaultText), String(vaultID) == vaultText,
              vaultID >= 0
        else { throw .malformedVault }
        guard let node = single["node"], let vault = VaultDomainID(nodeID: NodeID(rawValue: node), vaultID: vaultID)
        else { throw .malformedNode }
        let folder = try Self.folder(single["folder"] ?? "/")
        self.init(vault: vault, folder: folder, selection: names)
    }

    /// An absolute vault path: no NUL, no `.` or `..` component, at most ``maxPathBytes``. Empty components (`//`, a
    /// trailing `/`) mean nothing and are dropped.
    static func folder(_ text: String) throws(Problem) -> VaultPath {
        guard text.hasPrefix("/"), text.utf8.count <= maxPathBytes, !text.contains("\u{0}") else {
            throw .malformedFolder
        }
        let parts = text.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.contains(where: { $0 == "." || $0 == ".." }) else { throw .malformedFolder }
        return VaultPath(normalizing: text)
    }
}

// MARK: - Following a link

/// What a folder probe found: the folder's entry names, that it doesn't exist (any more), or that the node couldn't
/// say (offline, refused).
public enum FolderProbe: Hashable, Sendable {
    case listed(Set<String>)
    case missing
    case failed
}

/// Where following a ``FilesLink`` lands once the node's vault list is known, and what to tell the person when that
/// isn't exactly where the link pointed.
public struct FilesLanding: Hashable, Sendable {
    public enum Place: Hashable, Sendable {
        /// The vault isn't on the node (any more): Files' vault chooser.
        case vaultChooser
        /// The vault, at `folder`, with `selection` (paths in it) selected.
        case folder(VaultPath, selection: [VaultPath])
    }

    public var place: Place
    /// One line, shown in Files (never an alert): why this isn't exactly the place the link named. nil when it is,
    /// and when the node couldn't be asked (the browser then shows that itself).
    public var notice: String?

    public init(place: Place, notice: String? = nil) {
        self.place = place
        self.notice = notice
    }
}

/// Following a ``FilesLink`` (the app): which node, then which vault, folder and selection, landing on the nearest
/// thing that still exists. Pure: the app supplies what it knows and a folder probe (`fs.dir.list`), tests a fake.
public enum FilesLinkResolver {
    /// Folders tried above a missing one before giving up and showing the vault's root.
    public static let maxWalk = 32

    /// The first step, as the link arrives: whether this Mac still has the node. nil: open the node's Files and follow
    /// the rest there (``land(_:vaults:probe:)``); otherwise the one line to show, on All Nodes.
    public static func nodeProblem(_ link: FilesLink, hasNode: Bool) -> String? {
        hasNode ? nil : Notice.nodeGone
    }

    /// Where the link lands on its node. `vaults` is the node's vault list (whether each listed vault can be opened
    /// here), nil when it couldn't be read (the vault is then tried as named). `probe` lists a folder of the link's
    /// vault; it is never asked about a vault the account can't open.
    public static func land(_ link: FilesLink, vaults: [Int64: Bool]?,
                            isolation: isolated (any Actor)? = #isolation,
                            probe: (VaultPath) async -> FolderProbe) async -> FilesLanding {
        if let vaults {
            guard let canOpen = vaults[link.vault.vaultID] else {
                return FilesLanding(place: .vaultChooser, notice: Notice.vaultGone)
            }
            // Listed but not openable (inactive, no file access): the browser explains that in place.
            guard canOpen else { return FilesLanding(place: .folder(.root, selection: [])) }
        }

        let wanted = link.folder
        switch await probe(wanted) {
        case .failed:
            // Can't tell now: go where the link says; the browser shows the node's answer.
            return FilesLanding(place: .folder(wanted, selection: link.selection.map(wanted.appending)))
        case .listed(let names):
            let present = link.selection.filter(names.contains)
            let missing = link.selection.count - present.count
            return FilesLanding(place: .folder(wanted, selection: present.map(wanted.appending)),
                                notice: missing == 0 ? nil : Notice.itemsGone(missing, of: link.selection))
        case .missing:
            break
        }

        // The folder is gone: the nearest folder above it that exists.
        var candidate = wanted
        for _ in 0..<maxWalk where !candidate.isRoot {
            candidate = candidate.parent
            switch await probe(candidate) {
            case .listed, .failed:
                return FilesLanding(place: .folder(candidate, selection: []),
                                    notice: Notice.folderGone(wanted, showing: candidate))
            case .missing:
                continue
            }
        }
        if !candidate.isRoot {
            // Deeper than the walk: the root, without asking about every folder on the way.
            switch await probe(.root) {
            case .listed, .failed:
                return FilesLanding(place: .folder(.root, selection: []), notice: Notice.folderGone(wanted, showing: .root))
            case .missing:
                break
            }
        }
        // Not even the root: the vault went away since the list was read.
        return FilesLanding(place: .vaultChooser, notice: Notice.vaultGone)
    }

    /// What the person reads, one line each.
    public enum Notice {
        public static let nodeGone = "This Mac no longer has the node that item is on, so Vaulthalla shows All Nodes."
        public static let vaultGone = "This node no longer offers the vault that item is in. Choose a vault instead."

        public static func folderGone(_ folder: VaultPath, showing: VaultPath) -> String {
            let shown = showing.isRoot ? "the vault's top level" : "“\(showing.name)”, the nearest folder that does"
            return "“\(folder.name)” no longer exists here. Showing \(shown)."
        }

        public static func itemsGone(_ count: Int, of selection: [String]) -> String {
            if selection.count == 1, let name = selection.first { return "“\(name)” is no longer in this folder." }
            return count == selection.count ? "Those items are no longer in this folder."
                : "\(count) of those items are no longer in this folder."
        }
    }
}
