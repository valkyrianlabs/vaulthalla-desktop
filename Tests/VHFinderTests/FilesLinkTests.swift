import Foundation
import Testing
import VHCore
import VHFinder
import VHNodes
import VHReplica

struct FilesLinkTests {
    private static let vault = VaultDomainID(nodeID: NodeID(rawValue: "local-3F2A"), vaultID: 7)!

    private static func item(_ path: String, kind: FinderItemKind = .file, root: Bool = false) -> FinderItem {
        FinderItem(entryID: Int64(path.utf8.count), parentEntryID: root ? nil : 1,
                   name: VaultPath(normalizing: path).name, path: path, kind: kind, size: 0, createdAt: "",
                   updatedAt: "", contentVersion: nil, metadataVersion: "m")
    }

    // MARK: Building and parsing

    /// Worth: catches a name with URL syntax in it (`&`, `=`, `+`, `#`, `%`, spaces, non-ASCII) arriving as another
    /// name, another parameter, or cut short, which would select the wrong file or none.
    @Test func roundTripsAwkwardNames() throws {
        let names = ["a&b=c.txt", "1+1 = 2.pdf", "#tag %20 x", "Résumé – 2026.docx", "日本語.txt", "?q"]
        let link = FilesLink(vault: Self.vault, folder: VaultPath(normalizing: "/Docs/Q&A + more"), selection: names)
        let parsed = try FilesLink(url: link.url)
        #expect(parsed == link)
        #expect(link.url.absoluteString.hasPrefix("vaulthalla://files?node=local-3F2A&vault=7&folder=/Docs/Q%26A%20%2B%20more"))
        #expect(FilesLink.claims(link.url))
        #expect(!FilesLink.claims(URL(string: "vaulthalla://pair?node=x&endpoints=h")!))
    }

    /// Worth: catches the extension opening the wrong place: a folder must open itself, files their folder with them
    /// selected, the vault's root itself, and only the first item's folder's items.
    @Test func buildsThePlaceFromFindersSelection() {
        let folder = FilesLink(items: [Self.item("/Photos/2026", kind: .directory)], in: Self.vault)
        #expect(folder == FilesLink(vault: Self.vault, folder: VaultPath(normalizing: "/Photos/2026")))

        let root = FilesLink(items: [Self.item("/", kind: .directory, root: true)], in: Self.vault)
        #expect(root == FilesLink(vault: Self.vault, folder: .root))

        let files = FilesLink(items: [Self.item("/Photos/a.jpg"), Self.item("/Photos/b"), Self.item("/Other/c.jpg"),
                                      Self.item("/Photos/a.jpg")], in: Self.vault)
        #expect(files == FilesLink(vault: Self.vault, folder: VaultPath(normalizing: "/Photos"), selection: ["a.jpg", "b"]))

        let topFile = FilesLink(items: [Self.item("/notes.md")], in: Self.vault)
        #expect(topFile == FilesLink(vault: Self.vault, folder: .root, selection: ["notes.md"]))

        let many = FilesLink(items: (0..<100).map { Self.item("/x/\($0)") }, in: Self.vault)
        #expect(many?.selection.count == FilesLink.maxSelection)
        #expect(FilesLink(items: [], in: Self.vault) == nil)
    }

    /// Worth: catches an untrusted link that escapes the vault path, names an id Vaulthalla never makes, hides a
    /// second value behind a first, or smuggles a path through a name, being followed instead of refused.
    @Test func refusesMalformedLinks() {
        func problem(_ text: String) -> FilesLink.Problem? {
            do { _ = try FilesLink(url: URL(string: text)!); return nil } catch { return error }
        }
        let base = "vaulthalla://files?node=n1&vault=7"
        #expect(problem("\(base)&folder=/a") == nil)
        #expect(problem(base) == nil)
        #expect(problem("vaulthalla://pair?node=n1&vault=7") == .notAFilesLink)
        #expect(problem("https://files?node=n1&vault=7") == .notAFilesLink)
        #expect(problem("vaulthalla://user@files?node=n1&vault=7") == .notAFilesLink)
        #expect(problem("vaulthalla://files/extra?node=n1&vault=7") == .notAFilesLink)
        #expect(problem("vaulthalla://files:99?node=n1&vault=7") == .notAFilesLink)
        #expect(problem("\(base)&node=n2") == .duplicateParameter("node"))
        #expect(problem("\(base)&folder=/a&folder=/b") == .duplicateParameter("folder"))
        #expect(problem("vaulthalla://files?node=n1") == .malformedVault)
        #expect(problem("vaulthalla://files?node=n1&vault=-1") == .malformedVault)
        #expect(problem("vaulthalla://files?node=n1&vault=07") == .malformedVault)
        #expect(problem("vaulthalla://files?vault=7") == .malformedNode)
        #expect(problem("vaulthalla://files?node=a.b&vault=7") == .malformedNode)
        #expect(problem("vaulthalla://files?node=a%2Fb&vault=7") == .malformedNode)
        #expect(problem("\(base)&folder=a/b") == .malformedFolder)
        #expect(problem("\(base)&folder=/a/../b") == .malformedFolder)
        #expect(problem("\(base)&folder=/a/./b") == .malformedFolder)
        #expect(problem("\(base)&folder=/a%00b") == .malformedFolder)
        #expect(problem("\(base)&folder=/\(String(repeating: "a", count: 4100))") == .malformedFolder)
        #expect(problem("\(base)&select=a%2Fb") == .malformedName)
        #expect(problem("\(base)&select=..") == .malformedName)
        #expect(problem("\(base)&select=") == .malformedName)
        let tooMany = (0...FilesLink.maxSelection).map { "&select=f\($0)" }.joined()
        #expect(problem(base + tooMany) == .tooManyItems)
        #expect(problem("\(base)&x=\(String(repeating: "a", count: FilesLink.maxLength))") == .tooLong)
        // Unknown parameters are ignored; empty components mean nothing.
        let lenient = try? FilesLink(url: URL(string: "VAULTHALLA://FILES?node=n1&vault=7&folder=//a//b/&token=x")!)
        #expect(lenient?.folder == VaultPath(normalizing: "/a/b"))
    }

    // MARK: Following

    /// A node that answers from a fixed tree: folder path to entry names; anything else is missing.
    private final class FakeNode: @unchecked Sendable {
        var tree: [String: Set<String>]
        var failing: Set<String> = []
        private(set) var asked: [String] = []

        init(_ tree: [String: Set<String>]) { self.tree = tree }

        func probe(_ folder: VaultPath) -> FolderProbe {
            asked.append(folder.rawValue)
            if failing.contains(folder.rawValue) { return .failed }
            return tree[folder.rawValue].map(FolderProbe.listed) ?? .missing
        }
    }

    private static func link(_ folder: String, _ names: [String] = []) -> FilesLink {
        FilesLink(vault: vault, folder: VaultPath(normalizing: folder), selection: names)
    }

    private static func folder(_ path: String, _ selected: [String] = []) -> FilesLanding.Place {
        let folder = VaultPath(normalizing: path)
        return .folder(folder, selection: selected.map(folder.appending))
    }

    /// Worth: catches the link landing anywhere but exactly where it points when everything still exists, or saying
    /// something when there is nothing to say.
    @Test func landsExactlyWhenEverythingExists() async {
        let node = FakeNode(["/Docs": ["a.txt", "b.txt"]])
        let landing = await FilesLinkResolver.land(Self.link("/Docs", ["a.txt", "b.txt"]), vaults: [7: true]) {
            node.probe($0)
        }
        #expect(landing == FilesLanding(place: Self.folder("/Docs", ["a.txt", "b.txt"])))
        #expect(node.asked == ["/Docs"])
    }

    /// Worth: catches a vanished vault, folder or file producing an error, a blank browser, or an alert per missing
    /// thing, instead of the nearest place that exists and one line saying so; and catches probing a vault the account
    /// can't open.
    @Test func landsOnTheNearestThingThatExists() async {
        let node = FakeNode(["/": ["Docs"], "/Docs": ["a.txt"]])
        func land(_ link: FilesLink, vaults: [Int64: Bool]? = [7: true]) async -> FilesLanding {
            await FilesLinkResolver.land(link, vaults: vaults) { node.probe($0) }
        }

        #expect(FilesLinkResolver.nodeProblem(Self.link("/"), hasNode: false) == FilesLinkResolver.Notice.nodeGone)
        #expect(FilesLinkResolver.nodeProblem(Self.link("/"), hasNode: true) == nil)

        #expect(await land(Self.link("/Docs"), vaults: [8: true])
            == FilesLanding(place: .vaultChooser, notice: FilesLinkResolver.Notice.vaultGone))
        #expect(await land(Self.link("/Docs", ["a.txt"]), vaults: [7: false]) == FilesLanding(place: Self.folder("/")))
        #expect(node.asked.isEmpty)

        #expect(await land(Self.link("/Docs/Old/Deeper", ["x"]))
            == FilesLanding(place: Self.folder("/Docs"),
                            notice: "“Deeper” no longer exists here. Showing “Docs”, the nearest folder that does."))
        #expect(await land(Self.link("/Gone"))
            == FilesLanding(place: Self.folder("/"), notice: "“Gone” no longer exists here. Showing the vault's top level."))

        #expect(await land(Self.link("/Docs", ["a.txt", "b.txt", "c.txt"]))
            == FilesLanding(place: Self.folder("/Docs", ["a.txt"]), notice: "2 of those items are no longer in this folder."))
        #expect(await land(Self.link("/Docs", ["b.txt"]))
            == FilesLanding(place: Self.folder("/Docs"), notice: "“b.txt” is no longer in this folder."))
        #expect(await land(Self.link("/Docs", ["b.txt", "c.txt"]))
            == FilesLanding(place: Self.folder("/Docs"), notice: "Those items are no longer in this folder."))

        // The vault vanished after its list was read: even the root is missing.
        node.tree = [:]
        #expect(await land(Self.link("/Docs"))
            == FilesLanding(place: .vaultChooser, notice: FilesLinkResolver.Notice.vaultGone))
    }

    /// Worth: catches an offline or refusing node turning into a "no longer exists" claim, and an unreadable vault
    /// list sending the person to the chooser instead of trying the vault.
    @Test func unknownIsNotMissing() async {
        let node = FakeNode([:])
        node.failing = ["/Docs"]
        let landing = await FilesLinkResolver.land(Self.link("/Docs", ["a.txt"]), vaults: nil) { node.probe($0) }
        #expect(landing == FilesLanding(place: Self.folder("/Docs", ["a.txt"])))
    }

    /// Worth: catches an untrusted link with thousands of missing folders turning into thousands of node requests.
    @Test func boundsTheWalkUp() async {
        let node = FakeNode(["/": []])
        let deep = "/" + (0..<500).map { "d\($0)" }.joined(separator: "/")
        let landing = await FilesLinkResolver.land(Self.link(deep), vaults: [7: true]) { node.probe($0) }
        #expect(landing.place == Self.folder("/"))
        #expect(node.asked.count == FilesLinkResolver.maxWalk + 2)
    }
}
