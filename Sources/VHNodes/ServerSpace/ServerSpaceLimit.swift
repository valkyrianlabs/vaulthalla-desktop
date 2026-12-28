import Foundation
public import VHContract
import VHTransport

/// How the vault stands to its limit (`local_limit_bytes`), from the server's last check.
public enum ServerSpaceLimit: Hashable, Sendable {
    case none
    /// The server checks after each sync of the vault, and hasn't yet.
    case unchecked
    case met
    /// Over it, and files still on their way to the buckets leave by themselves.
    case waiting(over: Int64)
    /// Over it, and somebody has to change something.
    case unmet(over: Int64, stays: [ServerSpaceStay])

    public init(_ status: WsModel.FsLocalStatus) {
        guard let limit = status.limitBytes else {
            self = .none
            return
        }
        guard let checked = status.checked else {
            self = .unchecked
            return
        }
        let over = checked.onDiskBytes - limit
        if over <= 0 {
            self = .met
        } else if checked.stays.isEmpty {
            self = .waiting(over: over)
        } else {
            self = .unmet(over: over, stays: checked.stays.map {
                ServerSpaceStay(reason: $0.reason, bucket: nil, text: ServerSpaceReason.text($0.reason, bucket: nil),
                                count: .init(files: $0.files, bytes: $0.bytes), paths: [])
            })
        }
    }

    public var text: String? {
        switch self {
        case .none: nil
        case .unchecked: "Not checked yet. The server checks the limit after each sync of the vault."
        case .met: "Within the limit."
        case .waiting(let over): "\(BucketText.size(over)) above the limit. The files leave the server once the buckets have them."
        case .unmet(let over, _): "The limit can't be met now: \(BucketText.size(over)) more than that has to stay on the server."
        }
    }

    public static let explanation = "The most this vault may take on the server's disk. Above it, the files that weren't opened for the longest time leave the disk. Kept files never do."
}

/// How much of a vault is on the server's disk.
public struct ServerSpaceUsage: Hashable, Sendable {
    public var all: ServerSpaceCount
    public var here: ServerSpaceCount
    public var kept: ServerSpaceCount
    /// Why nothing can be freed now; nil when something can.
    public var nothingCanGo: String?
    /// That holds until somebody changes the vault: the figures and a limit would say nothing.
    public var neverFrees: Bool

    public init(_ status: WsModel.FsLocalStatus) {
        all = .init(status.files)
        here = .init(status.onDisk)
        kept = .init(status.kept)
        nothingCanGo = status.cannot.map { ServerSpaceReason.nothingCanGo($0.reason, server: $0.text) }
        neverFrees = status.cannot.map { ServerSpaceReason.lasting.contains($0.reason) } ?? false
    }

    public var share: Double { all.bytes > 0 ? min(max(Double(here.bytes) / Double(all.bytes), 0), 1) : 0 }

    public var headline: String { "\(BucketText.size(here.bytes)) of \(BucketText.size(all.bytes)) on the server" }
    public var filesText: String { "\(here.files.formatted()) of \(BucketText.files(all.files))" }

    public var keptText: String? {
        kept.files > 0 ? "\(kept.text) \(kept.files == 1 ? "is" : "are") kept there by a setting." : nil
    }
}

/// What a hybrid vault says of the files it stores in the cloud.
public struct HybridSpace: Hashable, Sendable {
    public typealias Where = Ws.Fs.Store.Set.Payload.Where

    /// How what is added at the top of the vault is stored; nil for one this version doesn't know.
    public var newEntries: Where?
    /// Why nothing can be stored in the cloud only now, as the server says it.
    public var unavailable: String?
    /// Stored in the cloud and still on the server.
    public var leaving: ServerSpaceCount
    /// Why, as of ``checkedAt`` (ISO 8601).
    public var stays: [ServerSpaceStay]
    public var checkedAt: String?

    /// nil for a vault that isn't hybrid.
    public init?(_ status: WsModel.FsLocalStatus) {
        guard let hybrid = status.hybrid?.wrapped else { return nil }
        newEntries = Where(rawValue: hybrid.newEntries)
        unavailable = hybrid.unavailable.flatMap { text in text.first.map { $0.uppercased() + text.dropFirst() } }
        leaving = .init(hybrid.leaving)
        stays = hybrid.lastRun?.stays.map {
            ServerSpaceStay(reason: $0.reason, bucket: nil, text: ServerSpaceReason.text($0.reason, bucket: nil, server: $0.text),
                            count: .init(files: $0.files, bytes: $0.bytes), paths: [])
        } ?? []
        checkedAt = hybrid.lastRun?.at
    }

    public var leavingText: String? {
        guard leaving.files > 0 else { return nil }
        let one = leaving.files == 1
        return "\(leaving.text) stored in the cloud \(one ? "is" : "are") still on the server and \(one ? "leaves by itself" : "leave by themselves")."
    }

    public static func title(_ place: Where) -> String { (place == .disk ? ServerSpaceAction.disk : .cloud).title }
    public static let newEntriesTitle = "New files and folders at the top"
    public static let newEntriesText = "How they are stored until somebody chooses otherwise. What is there already stays as it is."
    public static let archivedTitle = "Store new files in the cloud?"
    public static let archivedText = "The bucket archives them: once a file has left the server, opening it takes a restore first, which lasts hours and is billed."

    public enum Answer: Hashable, Sendable {
        case done
        /// The bucket archives new files: nothing was changed, and the person has to agree first.
        case asksArchived
        /// In plain words.
        case refused(String)
    }

    /// Sets it, on the vault's root. `archivedOk`: the person agreed after ``Answer/asksArchived``.
    @MainActor public static func store(newEntries: Where, archivedOk: Bool, vaultID: Int64, on queries: NodeQueries) async -> Answer {
        defer { queries.refreshServerSpace() }
        do throws(WsError) {
            _ = try await queries.transport.send(Ws.Fs.Store.Set.self, payload: .init(
                vaultID: vaultID, path: "/", where: newEntries, apply: .value(true), archivedOk: archivedOk ? .value(true) : nil))
            return .done
        } catch {
            return error.code == "archived_only" && !archivedOk ? .asksArchived : .refused(ServerSpaceRefusal.text(error))
        }
    }
}

/// The limit while a person edits it.
public struct ServerSpaceLimitDraft: Hashable, Sendable {
    public typealias Payload = Ws.Storage.Vault.Update.Payload

    public var amount: String
    public var unit: ByteUnit
    private let saved: Int64?
    private let savedAmount: String
    private let savedUnit: ByteUnit

    public init(limit: Int64?) {
        saved = limit
        (savedAmount, savedUnit) = SettingsText.amount(bytes: limit ?? 0)
        (amount, unit) = (savedAmount, savedUnit)
    }

    public var hasLimit: Bool { saved != nil }
    private var trimmed: String { amount.trimmingCharacters(in: .whitespaces) }

    public var isChanged: Bool { trimmed != savedAmount || (!trimmed.isEmpty && unit != savedUnit) }

    /// nil for a size above nothing. A limit of 0 would free everything, so it is never taken for "no limit".
    public var problem: String? {
        guard let bytes = SettingsText.bytes(amount, unit: unit), bytes > 0 else {
            return hasLimit ? "Enter a size above 0, or remove the limit." : "Enter a size above 0."
        }
        return nil
    }

    /// nil until there is a changed, usable size.
    public func payload(vaultID: Int64) -> Payload? {
        guard isChanged, problem == nil, let bytes = SettingsText.bytes(amount, unit: unit) else { return nil }
        return Payload(id: vaultID, localLimitBytes: .value(bytes))
    }

    public static func removal(vaultID: Int64) -> Payload { Payload(id: vaultID, localLimitBytes: .null) }
}
