import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
@testable import VHTransport
@testable import VHNodes

/// Uploading over taken names: one question for all of them, nothing replaced unasked, and only what is known is said.
@Suite(.timeLimit(.minutes(1))) struct ReplaceFilesTests {
    private static func check(_ name: String = "report.pdf", there: String = "file", modified: Int64? = 1_795_600_000,
                              may: Bool = true, refusal: String? = nil, comparable: Bool = false, same: String? = nil,
                              since: Int64? = nil, large: Bool = false, older: Bool = false, free: String? = "report (2).pdf") -> WsModel.ReplaceCheck {
        .init(name: name, there: there, contentVersion: "\"g1-aa\"", sizeBytes: 2_000, storedAt: 1_795_700_000,
              modifiedAt: modified, mayReplace: may, refusal: refusal, comparable: comparable, same: same, sameSince: since,
              tooLarge: large, older: older, freeName: free)
    }

    private static func taken(_ check: WsModel.ReplaceCheck) -> TakenFile { .init(check: check, size: 1_000, modified: 1_795_650_000) }

    private static func json<T: Encodable>(_ value: T) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))) ?? .null
    }

    /// Worth: the time of the upload never stands as the file's own date.
    @Test func onlyAFilesOwnDateStandsAsChanged() {
        #expect(ReplaceText.there(Self.check()).contains(" · changed "))
        #expect(ReplaceText.there(Self.check(modified: nil)).contains(" · uploaded "))
        #expect(ReplaceText.there(Self.check(there: "folder")) == "A folder")
        #expect(!ReplaceText.incoming(.init(check: Self.check(), size: 5, modified: nil)).contains("changed"))
    }

    @Test func whatIsSaidOfOneFile() {
        #expect(ReplaceText.note(Self.check()) == nil)
        #expect(ReplaceText.note(Self.check(same: "now"))?.isWarning == false)
        #expect(ReplaceText.note(Self.check(same: "earlier", since: 1, older: true))?.text.hasPrefix("This is the version from ") == true)
        #expect(ReplaceText.note(Self.check(older: true))?.text == "Older than the file here")
        #expect(ReplaceText.note(Self.check(may: false, refusal: "a folder has this name"))?.text ==
            "Can’t be replaced: a folder has this name")
    }

    @Test func whereTheContentGoes() {
        #expect(ReplaceText.kept("trash", seconds: 86_400, files: 1).text ==
            "The file here goes to the trash and can be restored for 24 hours.")
        #expect(ReplaceText.kept("version", seconds: 0, files: 2).text == "The files here stay as an earlier version.")
        #expect(ReplaceText.kept("nothing", seconds: 0, files: 1).isWarning)
        #expect(ReplaceText.kept("trash", seconds: 86_400, files: 1, large: 1).text ==
            "The file here is too large for the trash, and gone for good once replaced.")
        #expect(ReplaceText.kept("trash", seconds: 86_400, files: 3, large: 1).text.contains("1 file is too large for it"))
        #expect(ReplaceText.kept("trash", seconds: 86_400, files: 1, lowSpace: true).isWarning)
        #expect(ReplaceText.kept("a new word", seconds: 0, files: 1).isWarning)
    }

    @Test func manyFilesInAFewSentences() {
        let all = [Self.check(), Self.check(same: "now"), Self.check(same: "earlier", older: true), Self.check(older: true),
                   Self.check(there: "folder", may: false)].map(Self.taken)
        #expect(ReplaceText.summary(all).count == 4)
        #expect(ReplaceText.title(all) == "5 files are already here")
        #expect(ReplaceText.title([Self.taken(Self.check("photos/a.jpg"))]) == "“a.jpg” is already here")
    }

    // MARK: Asking

    private static func file(_ name: String, _ content: String, in folder: URL) throws -> VaultLanes.UploadFile {
        let url = folder.appending(path: name)
        try Data(content.utf8).write(to: url)
        return .init(source: url, relativePath: name, size: Int64(content.utf8.count))
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vh-replace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @MainActor @Test func oneAnswerDecidesForEveryFile() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [try Self.file("new.txt", "a", in: folder), try Self.file("old.txt", "bb", in: folder),
                     try Self.file("same.txt", "ccc", in: folder), try Self.file("dir", "d", in: folder)]
        let node = ScriptedNode()
        node.answer("fs.replace.check") { payload in
            let asked = payload["files"]?.arrayValue ?? []
            let answers = asked.map { file -> WsModel.ReplaceCheck in
                let name = file["name"]?.stringValue ?? ""
                return switch name {
                case "new.txt": Self.check(name, there: "nothing", may: false, free: nil)
                case "same.txt": Self.check(name, comparable: true, same: file["digest"]?.stringValue == nil ? nil : "now", free: "same (2).txt")
                case "dir": Self.check(name, there: "folder", may: false, free: "dir (2)")
                default: Self.check(name, free: "old (2).txt")
                }
            }
            return .ok(Self.json(Ws.Fs.Replace.Check.Response(files: answers, kept: "trash", keptSeconds: 86_400, lowSpace: false,
                                                                   ask: true, asks: true, mayKeepVersions: true)))
        }
        let question = try #require(await ReplaceQuestion.ask(files, vaultID: 3, into: "/x", on: NodeQueries(transport: node)))
        #expect(question.taken.map(\.check.name) == ["old.txt", "same.txt", "dir"])
        #expect(question.others == 1)
        #expect(question.replaceable == 2)
        // The file's own date went along.
        #expect(node.payloads(of: "fs.replace.check").first?["files"]?.arrayValue?.first?["modified_at"]?.integerValue ?? 0 > 0)

        await question.compare()
        #expect(node.count(of: "fs.replace.check") == 2)
        #expect(!question.isComparing)
        let replaced = question.plan(.replace)
        #expect(replaced.map(\.relativePath) == ["new.txt", "old.txt", "dir (2)"])
        #expect(replaced.map(\.replaces) == [nil, "\"g1-aa\"", nil])
        let both = question.plan(.keepBoth)
        #expect(both.map(\.relativePath) == ["new.txt", "old (2).txt", "same (2).txt", "dir (2)"])
        #expect(both.allSatisfy { $0.replaces == nil })
    }

    /// Worth: who said "don't ask me again" isn't asked, and what happened is said afterwards; versions keep it as well.
    @MainActor @Test func whoIsNotAskedIsToldAfterwards() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [try Self.file("a.txt", "a", in: folder), try Self.file("dir", "d", in: folder)]
        let node = ScriptedNode()
        let state = Mutex((ask: true, kept: "trash"))
        node.answer("fs.replace.check") { payload in
            let now = state.withLock { $0 }
            let answers = (payload["files"]?.arrayValue ?? []).map { file in
                file["name"]?.stringValue == "dir" ? Self.check("dir", there: "folder", may: false, free: "dir (2)")
                    : Self.check("a.txt", older: true, free: "a (2).txt")
            }
            return .ok(Self.json(Ws.Fs.Replace.Check.Response(files: answers, kept: now.kept, keptSeconds: 86_400, lowSpace: false,
                                                             ask: now.ask, asks: now.ask, mayKeepVersions: now.kept != "version")))
        }
        node.answer("fs.replace.ask.set") { payload in
            state.withLock { $0.ask = payload["ask"]?.boolValue ?? true }
            return .ok(Self.json(Ws.Fs.Replace.Ask.Set.Response(ask: false)))
        }
        let queries = NodeQueries(transport: node)
        let first = try #require(await ReplaceQuestion.ask(files, vaultID: 3, into: "/", on: queries))
        #expect(first.isAsked && first.offersNeverAsk && first.offersVersions)
        #expect(await first.neverAskAgain())
        let next = try #require(await ReplaceQuestion.ask(files, vaultID: 3, into: "/", on: queries))
        #expect(!next.isAsked)
        #expect(next.plan(.replace).map(\.relativePath) == ["a.txt", "dir (2)"])
        #expect(next.doneNote == "Replaced 1 file, and put what was here into the trash. 1 file was older than what was here. "
            + "1 file couldn’t replace what is here, and is beside it.")
        // Refused: it says why, and nothing changed.
        node.answer("vault.recovery.update") { _ in .refuse("needs vault sync.config.edit", code: "denied") }
        await next.keepVersions()
        #expect(next.problem?.contains("sync.config.edit") == true && next.offersVersions)
        state.withLock { $0.kept = "version" }
        let versions = try #require(await ReplaceQuestion.ask(files, vaultID: 3, into: "/", on: queries))
        #expect(!versions.offersVersions && versions.doneNote?.contains("as earlier versions") == true)
        // Switched on from the window: the server says what they keep.
        state.withLock { $0 = (ask: true, kept: "trash") }
        let on = try #require(await ReplaceQuestion.ask(files, vaultID: 3, into: "/", on: queries))
        let status = VaultSettingsTests.statusJSON()
        node.answer("vault.recovery.update") { _ in
            state.withLock { $0.kept = "version" }
            return .ok(["status": status])
        }
        await on.keepVersions()
        #expect(on.problem == nil && !on.offersVersions)
        #expect(on.keptNote?.text == "The file here stays as an earlier version.")
    }

    /// Worth: "don't ask me again" means it, also where the old content is gone for good: asked once more, then never there.
    @MainActor @Test func whereTheOldContentIsLostItIsSaidForTheVault() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let node = ScriptedNode()
        let asked = Mutex(true)
        node.answer("fs.replace.ask.get") { _ in
            .ok(Self.json(Ws.Fs.Replace.Ask.Get.Response(ask: false, vaults: asked.withLock { $0 } ? [] : [.init(vaultID: 3, vaultName: "Family")])))
        }
        node.answer("fs.replace.check") { _ in
            .ok(Self.json(Ws.Fs.Replace.Check.Response(files: [Self.check("a.txt", free: "a (2).txt")], kept: "nothing", keptSeconds: 0,
                                                       lowSpace: false, ask: asked.withLock { $0 }, asks: false, mayKeepVersions: false)))
        }
        node.answer("fs.replace.ask.set") { payload in
            asked.withLock { $0 = payload["ask"]?.boolValue ?? true }
            return .ok(Self.json(Ws.Fs.Replace.Ask.Set.Response(ask: false)))
        }
        let queries = NodeQueries(transport: node)
        let files = [try Self.file("a.txt", "a", in: folder)]
        let question = try #require(await ReplaceQuestion.ask(files, vaultID: 3, into: "/", on: queries))
        #expect(question.isAsked && question.offersNeverAsk && question.neverAskIsForThisVault)
        #expect(question.keptNote?.text.contains("gone for good") == true)
        #expect(await question.neverAskAgain())
        #expect(node.payloads(of: "fs.replace.ask.set").first?["vault_id"]?.integerValue == 3)
        let next = try #require(await ReplaceQuestion.ask(files, vaultID: 3, into: "/", on: queries))
        #expect(!next.isAsked)
        #expect(next.doneNote == "Replaced 1 file. Its old content is gone for good.")
        // Listed beside the general choice, and switched back on alone or with it.
        #expect(await ReplaceAsking.current(on: queries)?.vaults.map(\.vaultName) == ["Family"])
        #expect(await ReplaceAsking.set(true, in: 3, on: queries) == nil)
        #expect(node.payloads(of: "fs.replace.ask.set").last?["vault_id"]?.integerValue == 3)
        #expect(await ReplaceAsking.current(on: queries)?.vaults.isEmpty == true)
        #expect(await ReplaceAsking.set(true, on: queries) == nil)
        #expect(node.payloads(of: "fs.replace.ask.set").last?["vault_id"] == nil, "asking again is for the whole account")
    }

    /// Worth: with more files than one call takes, no two files of the upload end up under one name, and the least is said.
    @MainActor @Test func anUploadCheckedInPartsIsOne() async {
        let names = ["x/a.jpg", "x/a (2).jpg", "b", "b", ".rc"]
        var checks = [Self.check(names[0], free: "x/a (2).jpg"), Self.check(names[1], there: "nothing", free: nil),
                      Self.check(names[2], free: "b (2)"), Self.check(names[3], free: "b (2)"), Self.check(names[4], free: ".rc (2)")]
        #expect(await ReplaceQuestion.giveOwnNames(&checks, names: names) { $0 != "x/a (3).jpg" })
        #expect(checks.map(\.freeName) == ["x/a (4).jpg", nil, "b (2)", "b (3)", ".rc (2)"])
        #expect(await !ReplaceQuestion.giveOwnNames(&checks, names: ["x/a (4).jpg", "", "", "", ""]) { _ in nil })

        let version = Ws.Fs.Replace.Check.Response(files: [], kept: "version", keptSeconds: 1, lowSpace: false, ask: false, asks: false,
                                                   mayKeepVersions: false)
        var trash = version
        trash.kept = "trash"
        trash.ask = true
        for both in [ReplaceQuestion.least(version, trash), ReplaceQuestion.least(trash, version)] {
            #expect(both.kept == "trash" && both.ask)
        }
    }

    /// Worth: a file with a date from a damaged file system uploads like any other.
    @Test func aDateNoFileCanHaveIsNotKnown() {
        let dated = { SourceIdentity(size: 1, modifiedSeconds: $0, modifiedNanoseconds: 0, inode: 1, device: 1).ownDate }
        #expect(dated(253_402_300_799) == 253_402_300_799)
        #expect(dated(253_402_300_800) == nil && dated(0) == nil && dated(-5) == nil)
    }

    /// Worth: a server without the check is not asked twice and nothing is replaced: it refuses taken names itself.
    @MainActor @Test func nothingIsAskedWhereNothingIsKnown() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try Self.file("a.txt", "a", in: folder)
        let node = ScriptedNode()
        node.answer("fs.replace.check") { _ in .refuse("Unknown command", code: "unknown_command") }
        #expect(await ReplaceQuestion.ask([file], vaultID: 3, into: "/", on: NodeQueries(transport: node)) == nil)
        node.answer("fs.replace.check") { _ in
            .ok(Self.json(Ws.Fs.Replace.Check.Response(files: [Self.check(there: "nothing")], kept: "trash", keptSeconds: 1, lowSpace: false,
                                                             ask: true, asks: true, mayKeepVersions: true)))
        }
        #expect(await ReplaceQuestion.ask([file], vaultID: 3, into: "/", on: NodeQueries(transport: node)) == nil)
    }
}
