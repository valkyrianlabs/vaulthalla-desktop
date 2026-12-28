import Foundation
public import Observation
public import VHContract
public import VHTransport

/// Uploading over names that are taken: what the server knows of both contents (`fs.replace.check`), what a person is
/// told of it, and what each answer means for every file. The same wording as the web console (web/src/models/replace.ts).
public struct TakenFile: Hashable, Sendable {
    public var check: WsModel.ReplaceCheck
    /// The file on this Mac.
    public var size: Int64
    /// Its own modification date, in seconds; nil: not known.
    public var modified: Int64?

    public init(check: WsModel.ReplaceCheck, size: Int64, modified: Int64?) {
        self.check = check
        self.size = size
        self.modified = modified
    }
}

public struct ReplaceNote: Hashable, Sendable {
    public var isWarning: Bool
    public var text: String

    public init(isWarning: Bool, text: String) {
        self.isWarning = isWarning
        self.text = text
    }
}

public enum ReplaceChoice: Hashable, Sendable { case replace, keepBoth }

public enum ReplaceText {
    private typealias Same = WsModel.ReplaceCheck.Same

    static func moment(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }

    private static func verb(_ count: Int, _ one: String, _ many: String) -> String {
        "\(count.formatted()) \(count == 1 ? one : many)"
    }

    /// Only a file's own date may stand as "changed"; when it was uploaded is something else, and says so.
    public static func there(_ check: WsModel.ReplaceCheck) -> String {
        guard check.there == WsModel.ReplaceCheck.There.file else { return "A folder" }
        let date = check.modifiedAt.map { "changed \(moment($0))" } ?? check.storedAt.map { "uploaded \(moment($0))" }
        return [check.sizeBytes.map(BucketText.size), date].compactMap(\.self).joined(separator: " · ")
    }

    public static func incoming(_ file: TakenFile) -> String {
        [BucketText.size(file.size), file.modified.map { "changed \(moment($0))" }].compactMap(\.self).joined(separator: " · ")
    }

    /// What is known of one file; nil: it is new content, and nothing speaks against it.
    public static func note(_ check: WsModel.ReplaceCheck) -> ReplaceNote? {
        if !check.mayReplace { return .init(isWarning: true, text: "Can’t be replaced: \(check.refusal ?? "you may not")") }
        if check.same == Same.now { return .init(isWarning: false, text: "The same content as the file here") }
        if check.same == Same.earlier {
            return .init(isWarning: true, text: check.sameSince.map { "This is the version from \(moment($0))" }
                ?? "This is an earlier version of the file here")
        }
        return check.older ? .init(isWarning: true, text: "Older than the file here") : nil
    }

    /// What becomes of the content that is there. `large` of the files are larger than the trash may be.
    public static func kept(_ kept: String, seconds: Int64, files: Int, large: Int = 0, lowSpace: Bool = false) -> ReplaceNote {
        typealias Kept = Ws.Fs.Replace.Check.Response.Kept
        let one = files == 1
        let what = one ? "The file here" : "The files here"
        switch kept {
        case Kept.version: return .init(isWarning: false, text: "\(what) \(one ? "stays" : "stay") as an earlier version.")
        case Kept.trash:
            if large >= files {
                return .init(isWarning: true, text: "\(what) \(one ? "is" : "are") too large for the trash, and gone for good once replaced.")
            }
            var text = "\(what) \(one ? "goes" : "go") to the trash and can be restored for \(TrashText.time(seconds))."
            if large > 0 { text += " \(verb(large, "file is", "files are")) too large for it, and gone for good once replaced." }
            if lowSpace { text += " This server is low on disk space, so \(one ? "it" : "they") may leave the trash early." }
            return .init(isWarning: large > 0 || lowSpace, text: text)
        default: return .init(isWarning: true, text: "This vault has no trash: \(what.lowercased()) \(one ? "is" : "are") gone for good once replaced.")
        }
    }

    public static func title(_ taken: [TakenFile]) -> String {
        taken.count == 1 ? "“\(VaultPath(normalizing: taken[0].check.name).name)” is already here"
            : "\(taken.count.formatted()) files are already here"
    }

    /// For many files: what the list comes to, one sentence each.
    public static func summary(_ taken: [TakenFile]) -> [ReplaceNote] {
        let can = taken.map(\.check).filter(\.mayReplace)
        let same = can.count { $0.same == Same.now }
        let earlier = can.count { $0.same == Same.earlier }
        let older = can.count { $0.same == nil && $0.older }
        let fixed = taken.count - can.count
        var notes: [ReplaceNote] = []
        if same > 0 { notes.append(.init(isWarning: false, text: "\(verb(same, "file has", "files have")) the same content as now and won’t be sent again.")) }
        if earlier > 0 { notes.append(.init(isWarning: true, text: "\(verb(earlier, "file is", "files are")) an earlier version of what is here.")) }
        if older > 0 { notes.append(.init(isWarning: true, text: "\(verb(older, "file is", "files are")) older than what is here.")) }
        if fixed > 0 { notes.append(.init(isWarning: true, text: "\(verb(fixed, "file", "files")) can’t replace what is here, and will be kept beside it.")) }
        return notes
    }

    /// Without a question: what the upload did about names that were taken. nil: nothing.
    public static func done(_ taken: [TakenFile], kept: String) -> String? {
        typealias Kept = Ws.Fs.Replace.Check.Response.Kept
        let can = taken.map(\.check).filter(\.mayReplace)
        let older = can.count { $0.same == nil && $0.older }
        let fixed = taken.count - can.count
        let lost = kept == Kept.nothing ? can.count { $0.same != WsModel.ReplaceCheck.Same.now }
            : kept == Kept.trash ? can.count { $0.tooLarge && $0.same != WsModel.ReplaceCheck.Same.now } : 0
        var parts: [String] = []
        if !can.isEmpty {
            let place = lost == can.count ? "" : kept == Kept.version ? ", and kept what was here as earlier versions"
                : kept == Kept.trash ? ", and put what was here into the trash" : ""
            parts.append("Replaced \(verb(can.count, "file", "files"))\(place).")
        }
        if lost > 0 {
            let whose = lost < can.count ? "The old content of \(verb(lost, "file", "files"))" : lost == 1 ? "Its old content" : "Their old content"
            parts.append("\(whose) is gone for good.")
        }
        if older > 0 { parts.append("\(verb(older, "file was", "files were")) older than what was here.") }
        if fixed > 0 {
            parts.append("\(verb(fixed, "file", "files")) couldn’t replace what is here, and \(fixed == 1 ? "is" : "are") beside it.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// The account's own choice whether to be asked before an upload replaces a file (`fs.replace.ask.*`). The server keeps
/// it, so it holds on every Mac and in the web console.
@MainActor
public enum ReplaceAsking {
    /// Whether they are asked, and the vaults where they aren't even when the old content is gone for good.
    public typealias Choice = Ws.Fs.Replace.Ask.Get.Response

    /// nil: the server has no such choice, or didn't say.
    public static func current(on queries: NodeQueries) async -> Choice? {
        guard queries.supports(command: .fsReplaceAskGet) != .no,
              case .success(let answer) = await queries.perform(Ws.Fs.Replace.Ask.Get.self, .init()) else { return nil }
        return answer
    }

    /// The reason when it failed. `vaultID`: only there, where the trash can't keep what is replaced. Without one, asking again
    /// ends that for every vault.
    public static func set(_ ask: Bool, in vaultID: Int64? = nil, on queries: NodeQueries) async -> String? {
        switch await queries.perform(Ws.Fs.Replace.Ask.Set.self, .init(ask: ask, vaultID: vaultID.map { .value($0) })) {
        case .success: nil
        case .needsConfirmation(let request): request.message
        case .failure(let error): error.message
        }
    }
}

/// One question for all taken names of an upload. Contents are compared while it is on the screen, where a digest can
/// tell more; nobody has to wait for that. Nothing is sent before ``plan(_:)``.
@MainActor @Observable
public final class ReplaceQuestion: Identifiable {
    public private(set) var isComparing = false
    private var kept: Ws.Fs.Replace.Check.Response
    /// Why the last of ``neverAskAgain()`` and ``keepVersions()`` failed.
    public private(set) var problem: String?

    private let files: [VaultLanes.UploadFile]
    private var checks: [WsModel.ReplaceCheck]
    private let dates: [Int64?]
    private let vaultID: Int64
    private let folder: String
    private let queries: NodeQueries

    /// The server takes this many files at once.
    static let most = 1000

    private init(files: [VaultLanes.UploadFile], checks: [WsModel.ReplaceCheck], dates: [Int64?], vaultID: Int64,
                 folder: String, kept: Ws.Fs.Replace.Check.Response, queries: NodeQueries) {
        self.files = files
        self.checks = checks
        self.dates = dates
        self.vaultID = vaultID
        self.folder = folder
        self.kept = kept
        self.queries = queries
    }

    /// nil: every name is free, or the server can't say (an older one, or no right to look there): it refuses what is
    /// taken itself then, as ever.
    public static func ask(_ files: [VaultLanes.UploadFile], vaultID: Int64, into folder: String,
                           on queries: NodeQueries) async -> ReplaceQuestion? {
        guard queries.supports(command: .fsReplaceCheck) != .no, !files.isEmpty else { return nil }
        let dates = await modified(files.map(\.source))
        var checks: [WsModel.ReplaceCheck] = []
        var kept: Ws.Fs.Replace.Check.Response?
        for start in stride(from: 0, to: files.count, by: most) {
            let part = start..<min(start + most, files.count)
            let asked = part.map { payload(files[$0], dates[$0]) }
            guard case .success(let answer) = await queries.perform(
                Ws.Fs.Replace.Check.self, .init(vaultID: vaultID, path: folder, files: asked)),
                answer.files.count == asked.count
            else { return nil }
            checks += answer.files
            kept = kept.map { least($0, answer) } ?? answer
        }
        if files.count > most {
            guard await giveOwnNames(&checks, names: files.map(\.relativePath), isFree: { name in
                let asked = Ws.Fs.Replace.Check.Payload.File(name: name, sizeBytes: 0)
                guard case .success(let answer) = await queries.perform(
                    Ws.Fs.Replace.Check.self, .init(vaultID: vaultID, path: folder, files: [asked])) else { return nil }
                return answer.files.first?.there == WsModel.ReplaceCheck.There.nothing
            }) else { return nil }
        }
        guard let kept, checks.contains(where: { $0.there != WsModel.ReplaceCheck.There.nothing }) else { return nil }
        return ReplaceQuestion(files: files, checks: checks, dates: dates, vaultID: vaultID, folder: folder, kept: kept,
                               queries: queries)
    }

    /// Of the answers for two parts of one upload: what is true of all its files.
    static func least(_ a: Ws.Fs.Replace.Check.Response, _ b: Ws.Fs.Replace.Check.Response) -> Ws.Fs.Replace.Check.Response {
        typealias Kept = Ws.Fs.Replace.Check.Response.Kept
        let order = [Kept.version, Kept.trash, Kept.nothing]
        var both = b
        if (order.firstIndex(of: a.kept) ?? order.count) > (order.firstIndex(of: b.kept) ?? order.count) { both.kept = a.kept }
        both.lowSpace = a.lowSpace || b.lowSpace
        both.ask = a.ask || b.ask
        return both
    }

    /// The free names of an upload whose files were checked in parts: the server keeps them apart within a part only.
    /// `isFree` asks it about a name; nil: it didn't say, and the result is false.
    static func giveOwnNames(_ checks: inout [WsModel.ReplaceCheck], names: [String],
                             isFree: (String) async -> Bool?) async -> Bool {
        var given = Set(names)
        for index in checks.indices {
            guard let first = checks[index].freeName else { continue }
            var name = first
            var number = 2
            while true {
                if !given.contains(name) {
                    if name == first { break }
                    guard let free = await isFree(name) else { return false }
                    if free { break }
                }
                name = numbered(names[index], number)
                number += 1
            }
            given.insert(name)
            checks[index].freeName = name
        }
        return true
    }

    /// "a/b (2).txt", as the server names them.
    private static func numbered(_ path: String, _ number: Int) -> String {
        let start = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        let end = path.lastIndex(of: ".").flatMap { $0 > start ? $0 : nil } ?? path.endIndex
        return "\(path[..<end]) (\(number))\(path[end...])"
    }

    @concurrent
    private static func modified(_ sources: [URL]) async -> [Int64?] {
        sources.map { SourceIdentity.of($0)?.ownDate }
    }

    private static func payload(_ file: VaultLanes.UploadFile, _ date: Int64?,
                                digest: String? = nil) -> Ws.Fs.Replace.Check.Payload.File {
        .init(name: file.relativePath, sizeBytes: file.size, modifiedAt: date.map { .value($0) },
              digest: digest.map { .value($0) })
    }

    /// Whether to ask at all: false where versions keep what is replaced, and for who asked not to be. Then ``plan(_:)``
    /// with `.replace` is the upload, and ``doneNote`` what it did.
    public var isAsked: Bool { kept.ask }
    public var doneNote: String? { ReplaceText.done(taken, kept: kept.kept) }

    private var changesSomething: Bool { replaceable > 0 && !isUnchanged }
    public var offersNeverAsk: Bool { changesSomething }
    /// The person said it for their account, and this is where the trash can't keep the old content: they can say it for this
    /// vault, too.
    public var neverAskIsForThisVault: Bool { !kept.asks }
    public var offersVersions: Bool { kept.mayKeepVersions && changesSomething }

    /// "Replace and don’t ask me again": true when the server has it, and the answer is `.replace`.
    public func neverAskAgain() async -> Bool {
        problem = await ReplaceAsking.set(false, in: neverAskIsForThisVault ? vaultID : nil, on: queries)
        return problem == nil
    }

    /// Switches local versioning on for the vault. What is replaced from now on, this upload included, stays as a version.
    public func keepVersions() async {
        var payload = Ws.Vault.Recovery.Update.Payload(vaultID: vaultID)
        payload.localVersioning = .init(enabled: true)
        switch await queries.perform(Ws.Vault.Recovery.Update.self, payload, invalidating: ["vault.recovery"]) {
        case .success:
            problem = nil
            kept.mayKeepVersions = false
            await askWhatIsKept()
        case .needsConfirmation(let request): problem = request.message
        case .failure(let error): problem = error.message
        }
    }

    /// Versions keep only what is on the server's disk, so the server says again what becomes of these.
    private func askWhatIsKept() async {
        var now: Ws.Fs.Replace.Check.Response?
        let indices = takenIndices
        for start in stride(from: 0, to: indices.count, by: Self.most) {
            let asked = indices[start..<min(start + Self.most, indices.count)].map { Self.payload(files[$0], dates[$0]) }
            guard case .success(let answer) = await queries.perform(
                Ws.Fs.Replace.Check.self, .init(vaultID: vaultID, path: folder, files: asked)) else { return }
            now = now.map { Self.least($0, answer) } ?? answer
        }
        if let now { kept = now }
    }

    private var takenIndices: [Int] { checks.indices.filter { checks[$0].there != WsModel.ReplaceCheck.There.nothing } }

    public var taken: [TakenFile] { takenIndices.map { .init(check: checks[$0], size: files[$0].size, modified: dates[$0]) } }

    /// Files of this upload whose name is free.
    public var others: Int { files.count - takenIndices.count }
    public var replaceable: Int { taken.count(where: \.check.mayReplace) }
    /// What becomes of what would be replaced; nil: nothing would be.
    public var keptNote: ReplaceNote? {
        let changes = checks.filter { $0.mayReplace && $0.same != WsModel.ReplaceCheck.Same.now }
        guard !changes.isEmpty else { return nil }
        return ReplaceText.kept(kept.kept, seconds: kept.keptSeconds, files: changes.count, large: changes.count(where: \.tooLarge),
                                lowSpace: kept.lowSpace)
    }
    /// Everything that is taken holds the same content already.
    public var isUnchanged: Bool { taken.allSatisfy { $0.check.mayReplace && $0.check.same == WsModel.ReplaceCheck.Same.now } }

    /// Reads the files a digest can tell more about, the small ones first. Ends when the calling task does.
    public func compare() async {
        let open = takenIndices.filter { checks[$0].comparable && checks[$0].same == nil }
            .sorted { files[$0].size < files[$1].size }
        guard !open.isEmpty, !isComparing else { return }
        isComparing = true
        defer { isComparing = false }
        for index in open {
            guard let digest = await Blake2b256.digest(of: files[index].source) else {
                if Task.isCancelled { return }
                continue
            }
            let result = await queries.perform(Ws.Fs.Replace.Check.self, .init(
                vaultID: vaultID, path: folder, files: [Self.payload(files[index], dates[index], digest: digest)]))
            guard !Task.isCancelled, case .success(let answer) = result, let more = answer.files.first else { return }
            // Only what the digest adds: the free names were given out for all files together.
            checks[index].same = more.same
            checks[index].sameSince = more.sameSince
        }
    }

    /// What to send. What can't be replaced is kept beside what is there, as the window says; what holds the same
    /// content already isn't sent.
    public func plan(_ choice: ReplaceChoice) -> [VaultLanes.UploadFile] {
        zip(files, checks).compactMap { file, check in
            var file = file
            if check.there == WsModel.ReplaceCheck.There.nothing { return file }
            if choice == .replace, check.mayReplace, let version = check.contentVersion {
                if check.same == WsModel.ReplaceCheck.Same.now { return nil }
                file.replaces = version
            } else if let free = check.freeName {
                file.relativePath = free
            }
            return file
        }
    }
}
