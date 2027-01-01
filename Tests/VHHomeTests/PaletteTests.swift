import Foundation
import Testing
import VHCore
import VHNodes
@testable import VHHome

/// What the command palette lists for whom, and which of it comes first.
@Suite struct PaletteTests {
    static let atlas = NodeID(rawValue: "atlas"), northstar = NodeID(rawValue: "northstar")
    static let admin = PaletteSource.Actor(isSuperAdmin: true, granted: [
        "admin.stats.view", "admin.vaults.user.view", "admin.vaults.self.create", "admin.vaults.user.edit", "admin.identities.users.view",
        "admin.identities.users.add", "admin.identities.groups.view", "admin.identities.groups.add", "admin.roles.admin.view", "admin.roles.vault.add",
        "admin.keys.api.self.create", "admin.s3_gateway.view", "admin.lockbox.use"])

    static func server(_ id: NodeID = atlas, _ name: String = "Atlas", actor: PaletteSource.Actor? = admin,
                       _ standing: PaletteSource.Server.Standing = .online) -> PaletteSource.Server {
        var server = PaletteSource.Server(id: id, name: name, host: "\(id.rawValue).local", standing: standing)
        server.sections = NodeSection.allCases
        server.actor = actor
        server.vaults = [.init(id: 1, name: "Documents", buckets: [.init(id: 1, name: "cellar"), .init(id: 2, name: "archive")]),
                         .init(id: 2, name: "Family Photos", hasFiles: false), .init(id: 3, name: "Shared", hasPage: false)]
        server.people = [.init(id: 7, name: "Mara Lind", about: "mara@example.com")]
        server.groups = [.init(id: 4, name: "Editors")]
        server.shares = [.init(id: "s1", name: "Report 2026", about: "Documents")]
        server.trends = [.init(key: "fs_cache_hit_rate", title: "Cache hit rate", now: "94%", words: "filesystem database")]
        server.findings = [alert("system.fuse.error_rate_elevated", "FUSE errors are high"), alert("system.db.slow", "Database is slow", .acknowledged)]
        (server.hasVaultTrends, server.makesLinks, server.pairsDevices, server.linksServers) = (true, true, true, true)
        return server
    }

    static func alert(_ code: String, _ title: String, _ state: HealthFindings.State = .active) -> NodeDigest.Alert {
        .init(code: code, severity: "warning", cardID: "system.fuse", title: title, message: "2% of operations fail.", state: state,
              remedies: [.init(id: "a", label: "Run it", kind: .command("x", effect: nil)), .init(id: "b", label: "Open Filesystem", kind: .open(href: "/health/filesystem"))])
    }

    static func source(_ servers: PaletteSource.Server...) -> PaletteSource {
        var source = PaletteSource(servers: servers, local: .init(vaults: [.init(uid: "u1", name: "Diary")], hasRoles: true))
        source.titles = [.syncConflicts: "Sync Conflicts", .s3Gateway: "S3 Gateway", .vaults: "Vaults", .files: "Files", .cost: "Cost"]
        source.openable = ["/health/filesystem"]
        source.attention = servers.flatMap { server in
            server.findings.filter { !$0.isAttended }.map {
                .init(id: "finding|\($0.id)", space: .servers, tone: .warn, subject: server.name, title: $0.title, message: $0.message, target: .finding(server.id, $0))
            }
        }
        return source
    }

    static func find(_ typed: String, _ source: PaletteSource = source(server()), recents: [String] = [], here: NodeID? = nil) -> [PaletteIndex.Hit] {
        PaletteIndex(PaletteCatalog.entries(source), recents: .init(recents), here: .init(node: here)).search(typed).flatMap(\.hits)
    }

    static func ids(_ source: PaletteSource) -> Set<String> { Set(PaletteCatalog.entries(source).map(\.id)) }

    // MARK: What matches

    @Test(arguments: [
        ("documents", "vault|1|atlas"), ("doc", "vault|1|atlas"), ("photos", "vault|2|atlas"), ("DÓCUMENTS", "vault|1|atlas"),
        ("s3g", "page|s3Gateway|atlas"), ("sgw", "page|s3Gateway|atlas"), ("fp", "vault|2|atlas"),
        ("dcmnts", "vault|1|atlas"), ("docuemnts", "vault|1|atlas"), ("mara", "user|7|atlas"), ("example.com", "user|7|atlas"),
        ("editors", "group|4|atlas"), ("report 2026", "share|s1|atlas"), ("cache hit", "trend|fs_cache_hit_rate|atlas"),
        ("new vault atlas", "do|vault|atlas"), ("sync archive", "do|sync|1|2|atlas"), ("fuse errors", "finding|atlas|system.fuse|system.fuse.error_rate_elevated"),
        ("atlas", "server|atlas"), ("diary", "local|u1"), ("touch id", "settings|security"), ("stngs", "do|settings"),
    ])
    func finds(_ typed: String, _ id: String) throws {
        #expect(try #require(Self.find(typed).first).id == id)
    }

    @Test func saysWhichLettersWereFound() throws {
        func marked(_ typed: String) throws -> [String] {
            let hit = try #require(Self.find(typed).first), title = Array(hit.entry.title)
            return hit.marks.map { String(title[$0]) }
        }
        #expect(try marked("photos") == ["Photos"])
        #expect(try marked("fam pho") == ["Fam", "Pho"])
        #expect(try marked("fp") == ["F", "P"])
    }

    @Test func letterSaladFindsNothing() {
        #expect(Self.find("zzqx").isEmpty)
        #expect(Self.find("documents zzqx").isEmpty)
    }

    /// Letters that are merely all there don't stand beside a name that was really typed.
    @Test func scatteredLettersYieldToARealMatch() {
        let index = PaletteIndex([.init("a", .page, "Cost", target: .home), .init("b", .page, "Chosen settings", target: .home)])
        #expect(index.search("cost").flatMap(\.hits).map(\.id) == ["a"])
        #expect(PaletteIndex([.init("b", .page, "Chosen settings", target: .home)]).search("cost").flatMap(\.hits).map(\.id) == ["b"])
    }

    /// "fuse" is one letter from "use": that isn't said beside what is called so.
    @Test func aTypoYieldsToARealMatch() {
        #expect(Self.find("fuse").allSatisfy { $0.id != "access|users|atlas" })
    }

    // MARK: What comes first

    @Test func aChoiceMadeBeforeComesFirstAmongEquals() {
        let source = Self.source(Self.server(), Self.server(Self.northstar, "Northstar"))
        #expect(Self.find("documents", source).first?.id == "vault|1|atlas")
        #expect(Self.find("documents", source, recents: ["vault|1|northstar"]).first?.id == "vault|1|northstar")
        // But never over the thing that is called exactly that.
        #expect(Self.find("documents", source, recents: ["share|s1|atlas"]).first?.id == "vault|1|atlas")
    }

    @Test func theServerOnScreenComesFirst() {
        let source = Self.source(Self.server(), Self.server(Self.northstar, "Northstar"))
        #expect(Self.find("files", source, here: Self.northstar).first?.id == "page|files|northstar")
    }

    @Test func aKindShowsSixAtMostAndTheBestKindIsFirst() {
        var server = Self.server()
        server.vaults = (1...20).map { .init(id: $0, name: "Archive \($0)") }
        server.hasVaultTrends = false
        let sections = PaletteIndex(PaletteCatalog.entries(Self.source(server))).search("archive")
        #expect(sections.first?.heading == .kind(.vault))
        #expect(sections.first?.hits.count == 6)
    }

    @Test func recentsKeepTheNewestOnce() {
        var recents = PaletteRecents()
        for id in ["a", "b", "a"] { recents.note(id) }
        #expect(recents.ids == ["a", "b"])
        for n in 0..<40 { recents.note("\(n)") }
        #expect(recents.ids.count == PaletteRecents.most && recents.ids.first == "39")
    }

    // MARK: Nothing typed

    @Test func withNothingTypedItShowsWhatNeedsAttentionAndThePlaces() {
        let index = PaletteIndex(PaletteCatalog.entries(Self.source(Self.server())),
                                 recents: .init(["vault|1|atlas", "do|addNode", "gone|9", "page|files|atlas", "page|home"]), here: .init(node: Self.atlas, place: "vault|1|atlas"))
        let sections = index.search("  ")
        #expect(sections.map(\.heading) == [.attention, .recent, .kind(.action), .kind(.page)])
        #expect(sections[0].hits.map(\.entry.title) == ["FUSE errors are high"])
        // Not where the window is, not an action, not what is gone.
        #expect(sections[1].hits.map(\.id) == ["page|files|atlas", "page|home"])
        // What was done before, then what this server is for.
        #expect(!sections[3].hits.contains { ["page|files|atlas", "page|home"].contains($0.id) }, "a place is there once")
        #expect(sections[2].hits.prefix(2).map(\.id) == ["do|addNode", "do|vault|atlas"])
    }

    // MARK: For whom

    @Test func aRoleSeesOnlyWhatItMay() {
        let ids = Self.ids(Self.source(Self.server(actor: .init(granted: ["admin.vaults.self.view"]))))
        #expect(ids.isSuperset(of: ["page|files|atlas", "page|vaults|atlas", "page|devices|atlas", "vault|1|atlas", "share|s1|atlas", "do|share|atlas"]))
        for hidden in ["page|cost|atlas", "page|credentials|atlas", "page|lockboxes|atlas", "page|email|atlas", "page|s3Gateway|atlas", "health|storage|atlas",
                       "access|users|atlas", "access|roles|atlas", "user|7|atlas", "group|4|atlas", "trend|fs_cache_hit_rate|atlas", "do|vault|atlas", "do|user|atlas",
                       "do|lockbox|atlas", "do|credential|atlas", "do|accept|atlas", "do|link", "do|sync|1|1|atlas", "finding|atlas|system.fuse|system.db.slow"] {
            #expect(!ids.contains(hidden), "\(hidden)")
        }
    }

    /// Before the server says who is asking, only what everybody has.
    @Test func anUnknownAccountIsGivenNothing() {
        let ids = Self.ids(Self.source(Self.server(actor: nil)))
        #expect(ids.contains("page|files|atlas"))
        #expect(!ids.contains("page|vaults|atlas") && !ids.contains("user|7|atlas") && !ids.contains("do|vault|atlas"))
    }

    @Test func anAdministratorSeesTheRest() {
        let ids = Self.ids(Self.source(Self.server()))
        #expect(ids.isSuperset(of: ["page|cost|atlas", "health|storage|atlas", "access|users|atlas", "user|7|atlas", "trend|fs_cache_hit_rate|atlas",
                                    "vaultTrends|1|atlas", "do|vault|atlas", "do|user|atlas", "do|group|atlas", "do|vaultRole|atlas", "do|accept|atlas",
                                    "do|link", "do|sync|1|1|atlas", "do|credential|atlas", "do|device|atlas"]))
        // A role it can't make isn't offered, a vault with one bucket or none has no Sync Now.
        #expect(!ids.contains("do|adminRole|atlas") && !ids.contains { $0.hasPrefix("do|sync|2|") })
    }

    @Test func namesBehindTheSensitiveGateStayBehindIt() {
        var source = Self.source(Self.server())
        source.isSensitiveShut = true
        let ids = Self.ids(source)
        #expect(!ids.contains("user|7|atlas") && !ids.contains("group|4|atlas"))
        #expect(ids.contains("do|unlockSensitive") && ids.contains("access|users|atlas"))
        #expect(Self.find("unlock people", source).first?.id == "do|unlockSensitive")
    }

    @Test func aServerThatIsNotThereOffersTheWayBack() {
        let unpaired = Self.ids(Self.source(Self.server(.init(rawValue: "x"), "New", actor: nil, .unpaired(again: false))))
        #expect(unpaired.contains("server|x") && unpaired.contains("do|pair|x") && !unpaired.contains("page|files|x"))
        let away = Self.ids(Self.source(Self.server(actor: Self.admin, .away("Offline"))))
        #expect(away.contains("do|retry|atlas") && away.contains("page|files|atlas") && !away.contains("do|vault|atlas"))
    }

    @Test func withoutServersTheAppIsStillThere() {
        let source = PaletteSource()
        #expect(Self.find("add", source).first?.id == "do|addNode")
        #expect(Self.find("security", source).first?.id == "settings|security")
        #expect(!Self.ids(source).contains("page|keys"))
    }

    // MARK: Where it leads

    @Test func aFindingOpensItselfAndItsRemedySecond() throws {
        let entry = try #require(Self.find("fuse errors").first?.entry)
        #expect(entry.target == .finding(Self.atlas, "system.fuse.error_rate_elevated"))
        #expect(entry.second == .init("Open Filesystem", .remedy(Self.atlas, "/health/filesystem")))
        #expect(entry.place == "Atlas")
    }

    @Test func aVaultOpensItsPageOrItsFiles() throws {
        let entries = Dictionary(uniqueKeysWithValues: PaletteCatalog.entries(Self.source(Self.server())).map { ($0.id, $0) })
        #expect(entries["vault|1|atlas"]?.target == .vault(Self.atlas, 1))
        #expect(entries["vault|1|atlas"]?.second?.target == .files(Self.atlas, 1))
        #expect(entries["vault|2|atlas"]?.second == nil)
        #expect(entries["vault|3|atlas"]?.target == .files(Self.atlas, 3))
    }

    /// The list is drawn by id, and every row of a server names it.
    @Test func idsAreUniqueAndServersAreNamed() {
        let entries = PaletteCatalog.entries(Self.source(Self.server(), Self.server(Self.northstar, "Northstar")))
        #expect(Set(entries.map(\.id)).count == entries.count)
        #expect(entries.allSatisfy { $0.node == nil || $0.place != nil })
    }
}
