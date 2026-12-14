import Foundation
import Testing
import VHCore
import VHPreview
@testable import VHVault
@testable import VHVaultEngine

// MARK: - fixtures: entries as the engine lists them, made in memory

private func uid(_ n: Int) -> String {
    // 26 characters, as the engine's uids are; distinct per n ("z" is no base-32 digit here).
    let digits = String(n, radix: 32)
    return String(repeating: "z", count: 26 - digits.count) + digits
}

private func entry(_ n: Int, _ name: String, in parent: Int?, kind: EntryKind = .file, size: UInt64? = nil,
                   mtime: String? = "2026-12-01T10:00:00Z", trashed: Bool = false, target: String? = nil) -> VaultEntry {
    VaultEntry(uid: uid(n), kind: kind, parent: parent.map(uid), name: name, trashed: trashed,
               size: kind == .file ? (size ?? 0) : nil, mode: 0, keyVersion: kind == .file ? 2 : 0, mtime: mtime,
               generation: kind == .file ? "ab\(n)" : nil, target: target,
               objectSize: kind == .file ? (size ?? 0) + 64 : nil, versionID: nil, versions: [])
}

/// The vault root (1) holding Photos (2) with Café.jpg and 2026 (5) inside it, Notes.txt, a link, and things that
/// must not show: a trashed file, a tombstone and an entry under an unknown folder.
private func sampleTree() -> DesktopVaultTree {
    DesktopVaultTree(rootUID: uid(1), entries: [
        entry(1, "", in: nil, kind: .directory, mtime: "2026-11-30T09:00:00Z"),
        entry(2, "Photos", in: 1, kind: .directory),
        entry(3, "Café.jpg", in: 2, size: 1000),
        entry(4, "Notes.txt", in: 1, size: 20, mtime: nil),
        entry(5, "2026", in: 2, kind: .directory, mtime: nil),
        entry(6, "RÉSUMÉ.pdf", in: 5, size: 300),
        entry(7, "old.txt", in: 1, size: 5000, trashed: true),
        entry(8, "gone", in: 1, kind: .tombstone),
        entry(9, "orphan.txt", in: 99, size: 7),
        entry(10, "latest", in: 1, kind: .symlink, target: "Photos/Café.jpg"),
    ])
}

private func facts(_ list: [FileInfoFact]) -> [String: FileInfoFact.Value] {
    Dictionary(list.map { ($0.term, $0.value) }, uniquingKeysWith: { a, _ in a })
}

/// A Desktop-held vault's tree held in memory, the info sidebar's facts from it, and search by name over it.
///
/// Worth: catches a trashed or unreachable entry showing, a folder's counts or total size wrong (or a byte counted twice
/// in a selection), a fact shown that the manifest doesn't record (a creation time, a guessed date) or a server-only
/// one, a search that misses on case or diacritics, finds trashed entries, keeps running after it was superseded, or
/// blocks on a large tree; and the app reading the engine or the kept thumbnails wrongly.
@Suite struct DesktopVaultTreeTests {
    // MARK: the tree

    @Test func holdsTheLiveTreeWithFolderTotals() throws {
        let tree = sampleTree()
        #expect(tree.count == 7)  // root, Photos, Café.jpg, Notes.txt, 2026, RÉSUMÉ.pdf, latest
        #expect(tree.item(uid(7)) == nil && tree.item(uid(8)) == nil && tree.item(uid(9)) == nil)
        #expect(Set(tree.children(of: uid(1)).map(\.name)) == ["Photos", "Notes.txt", "latest"])
        #expect(tree.children(of: uid(3)).isEmpty)

        let root = try #require(tree.totals(of: uid(1)))
        #expect(root == .init(children: 3, files: 4, folders: 2, bytes: 1320))
        #expect(tree.totals(of: uid(2)) == .init(children: 2, files: 2, folders: 1, bytes: 1300))
        #expect(tree.totals(of: uid(3)) == nil)

        #expect(tree.path(of: uid(1)) == "/")
        #expect(tree.path(of: uid(6)) == "/Photos/2026/RÉSUMÉ.pdf")
        #expect(tree.ancestry(of: uid(6)).map(\.uid) == [uid(1), uid(2), uid(5), uid(6)])
        #expect(tree.ancestry(of: uid(99)).isEmpty)
        // What the manifest records, as it records it: a file's sealed size and key version, no time when there is none.
        let cafe = try #require(tree.item(uid(3)))
        #expect(cafe.size == 1000 && cafe.storedSize == 1064 && cafe.keyVersion == 2)
        #expect(cafe.modified == Date(timeIntervalSince1970: 1_796_119_200))
        #expect(tree.item(uid(4))?.modified == nil)
    }

    @Test func aRootTheEngineDidNotListIsStillTheRoot() {
        let tree = DesktopVaultTree(rootUID: uid(1), entries: [entry(2, "a.txt", in: 1, size: 3)])
        #expect(tree.root.isDirectory && tree.root.name.isEmpty)
        #expect(tree.totals(of: uid(1))?.bytes == 3)
    }

    // MARK: details

    @Test func aFilesFactsAreWhatTheManifestRecords() throws {
        let tree = sampleTree()
        let list = DesktopVaultFacts.item(try #require(tree.item(uid(3))), in: tree, kind: "JPEG image", vault: "Family")
        #expect(list.map(\.term) == ["Kind", "Size", "Modified", "On this Mac", "Encrypted size", "Sealed with", "Path",
                                      "Vault", "Kept by"])
        let f = facts(list)
        #expect(f["Kind"] == .text("JPEG image"))
        #expect(f["Size"] == .bytes(1000))
        #expect(f["Encrypted size"] == .bytes(1064))
        #expect(f["Modified"] == .date(Date(timeIntervalSince1970: 1_796_119_200)))
        #expect(f["On this Mac"] == .text(DesktopVaultFacts.notDownloaded))
        #expect(f["Sealed with"] == .text("Vault key version 2"))
        #expect(f["Path"] == .text("/Photos/Café.jpg"))
        #expect(f["Vault"] == .text("Family") && f["Kept by"] == .text("This Mac"))
        // Never a creation time (the manifest has none), and no time at all when it records none.
        #expect(f["Created"] == nil)
        let notes = facts(DesktopVaultFacts.item(try #require(tree.item(uid(4))), in: tree, kind: "Plain text", vault: "Family"))
        #expect(notes["Modified"] == nil && notes["Created"] == nil)
    }

    @Test func aFoldersFactsCountWhatIsInIt() throws {
        let tree = sampleTree()
        let photos = facts(DesktopVaultFacts.item(try #require(tree.item(uid(2))), in: tree, kind: "Folder", vault: "V"))
        #expect(photos["Kind"] == .text("Folder"))
        #expect(photos["Size"] == .bytes(1300))
        #expect(photos["Contains"] == .text("2 items"))
        #expect(photos["In all"] == .text("2 files in 1 folder"))
        #expect(photos["On this Mac"] == nil && photos["Sealed with"] == nil)

        let root = facts(DesktopVaultFacts.item(tree.root, in: tree, kind: "Folder", vault: "V"))
        #expect(root["Kind"] == .text("Vault root") && root["Path"] == .text("/"))
        #expect(root["In all"] == .text("4 files in 2 folders"))
        // A folder of files only: no "In all" line repeating "Contains".
        let year = facts(DesktopVaultFacts.item(try #require(tree.item(uid(5))), in: tree, kind: "Folder", vault: "V"))
        #expect(year["Contains"] == .text("1 item") && year["In all"] == nil && year["Modified"] == nil)

        let link = facts(DesktopVaultFacts.item(try #require(tree.item(uid(10))), in: tree, kind: "Symbolic link", vault: "V"))
        #expect(link["Links to"] == .text("Photos/Café.jpg") && link["On this Mac"] == nil)
    }

    @Test func aSelectionCountsEachByteOnce() throws {
        let tree = sampleTree()
        let photos = try #require(tree.item(uid(2)))
        let cafe = try #require(tree.item(uid(3)))
        let notes = try #require(tree.item(uid(4)))
        // Café.jpg is inside Photos: its bytes are in the folder's total already.
        let f = facts(DesktopVaultFacts.selection([photos, cafe, notes], in: tree, folder: nil, vault: "V"))
        #expect(f["Selected"] == .text("3 items (1 folder)"))
        #expect(f["Total size"] == .bytes(1320))
        #expect(f["In"] == nil)
        let inRoot = facts(DesktopVaultFacts.selection([cafe, notes], in: tree, folder: "/", vault: "V"))
        #expect(inRoot["Total size"] == .bytes(1020) && inRoot["In"] == .text("/"))
    }

    // MARK: search

    @Test func searchIgnoresCaseAndDiacritics() throws {
        let tree = sampleTree()
        #expect(tree.search("cafe")?.items.map(\.name) == ["Café.jpg"])
        #expect(tree.search("CAFÉ")?.items.map(\.name) == ["Café.jpg"])
        #expect(tree.search("résumé")?.items.map(\.name) == ["RÉSUMÉ.pdf"])
        #expect(tree.search("  resume ")?.items.map(\.name) == ["RÉSUMÉ.pdf"])
        // A decomposed query finds a composed name.
        #expect(tree.search("Cafe\u{301}")?.items.map(\.name) == ["Café.jpg"])
        // Folders and links are found; trashed and unreachable entries are not; nor the root.
        #expect(tree.search("photo")?.items.map(\.name) == ["Photos"])
        #expect(tree.search("latest")?.items.count == 1)
        #expect(tree.search("old")?.total == 0)
        #expect(tree.search("orphan")?.total == 0)
        #expect(tree.search("   ") == .init(items: [], total: 0))
    }

    @Test func searchShowsShallowerEntriesFirstAndCountsTheRest() throws {
        // report.txt at every depth; the shown ones are the shallowest, ordered by name as Finder orders them.
        var entries = [entry(1, "", in: nil, kind: .directory)]
        var parent = 1
        for depth in 0 ..< 6 {
            let folder = 100 + depth
            entries.append(entry(folder, "level \(depth)", in: parent, kind: .directory))
            entries.append(entry(200 + depth, "report \(10 - depth).txt", in: parent, size: 1))
            parent = folder
        }
        let tree = DesktopVaultTree(rootUID: uid(1), entries: entries)
        let result = try #require(tree.search("REPORT", limit: 3))
        #expect(result.total == 6 && result.isTruncated)
        #expect(result.items.map(\.name) == ["report 8.txt", "report 9.txt", "report 10.txt"])
    }

    @Test func aSupersededSearchStops() async throws {
        let tree = largeTree(folders: 10, filesPerFolder: 1000)
        // Asked every few thousand entries: stops at the first check after it is superseded.
        var checks = 0
        #expect(tree.search("file", isCancelled: { checks += 1; return checks > 1 }) == nil)
        #expect(checks == 2)
        // A cancelled task gets nothing.
        let task = Task { () -> DesktopVaultTree.SearchResult? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await tree.searching("file")
        }
        #expect(await task.value == nil)
        #expect(await tree.searching("file 7")?.total == 10 * 111)
    }

    @Test func aLargeTreeIsBuiltAndSearchedQuickly() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let tree = largeTree(folders: 200, filesPerFolder: 500)  // 100,000 files
        let built = clock.now
        let result = try #require(await tree.searching("FILE 42"))
        let searched = clock.now
        #expect(tree.count == 1 + 200 + 100_000)
        // "file 42", "file 420"..."file 429" in each folder.
        #expect(result.total == 200 * 11)
        #expect(result.items.count == 1000 && result.isTruncated)
        #expect(tree.totals(of: tree.rootUID) == .init(children: 200, files: 100_000, folders: 200, bytes: 100_000 * 10))
        // Generous bounds (a loaded CI Mac): what matters is that neither is anywhere near a visible stall.
        #expect(built - start < .seconds(5))
        #expect(searched - built < .seconds(1))
    }

    private func largeTree(folders: Int, filesPerFolder: Int) -> DesktopVaultTree {
        var entries = [entry(1, "", in: nil, kind: .directory)]
        entries.reserveCapacity(1 + folders * (filesPerFolder + 1))
        var n = 2
        for f in 0 ..< folders {
            let folder = n
            entries.append(entry(folder, "Folder \(f)", in: 1, kind: .directory))
            n += 1
            for i in 0 ..< filesPerFolder {
                entries.append(entry(n, "File \(i).dat", in: folder, size: 10))
                n += 1
            }
        }
        return DesktopVaultTree(rootUID: uid(1), entries: entries)
    }

    // MARK: through the engine

    @Test func readsTheEnginesWorkingContent() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let vault = try f.created()
        let root = try vault.rootUID()
        let docs = try vault.mkdir(parent: root, name: "Docs")
        try vault.write(content(1234), parent: docs.uid, name: "Été.txt")
        let gone = try vault.write(content(10), parent: root, name: "gone.txt").entry
        try vault.trashEntry(gone.uid)

        let tree = try await DesktopVaultTree.load(from: vault)
        #expect(tree.rootUID == root)
        #expect(Set(tree.children(of: root).map(\.name)) == ["Docs"])
        #expect(tree.totals(of: root) == .init(children: 1, files: 1, folders: 1, bytes: 1234))
        let file = try #require(tree.search("ete")?.items.first)
        #expect(tree.path(of: file.uid) == "/Docs/Été.txt")
        #expect(file.size == 1234 && (file.storedSize ?? 0) > 1234 && file.keyVersion == 1 && file.modified != nil)
    }

    @Test func theAppReadsTheThumbnailsThisMacKeptForTheCurrentVersionOnly() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let vault = try f.created()
        let file = try vault.write(content(100), parent: try vault.rootUID(), name: "a.png").entry
        let generation = try #require(file.generation)
        let directory = f.directory.appending(path: "thumbnails")
        let small = testImage(width: 20, height: 10)
        let large = testImage(width: 40, height: 20)
        try ThumbnailCache(directory: directory).store(
            ThumbnailBundle(fileUID: file.uid, generation: generation, images: [256: small, 512: large]),
            sealer: vault.derivedSealer)

        #expect(vault.keptThumbnail(in: directory, fileUID: file.uid, generation: generation, pixels: 200) == small)
        #expect(vault.keptThumbnail(in: directory, fileUID: file.uid, generation: generation, pixels: 1024) == large)
        #expect(vault.keptThumbnail(in: directory, fileUID: file.uid, generation: "another", pixels: 200) == nil)
        #expect(vault.keptThumbnail(in: f.directory.appending(path: "none"), fileUID: file.uid, generation: generation,
                                    pixels: 200) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.directory.appending(path: "none").path(percentEncoded: false)))
    }
}
