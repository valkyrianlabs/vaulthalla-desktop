public import Foundation
public import VHContract

/// The colour a lockbox's state reads in. The app maps it to its own status tones; neutral and info are never green.
public enum LockboxTone: Sendable, Hashable {
    case ok, info, warn, danger, neutral
}

/// Who can open a lockbox, in the words the list uses.
public enum LockboxOpener: Sendable, Hashable {
    /// A device opener whose key this Mac holds.
    case thisMac
    /// A device opener this Mac holds no key for: another Mac, or this one before its key was removed.
    case otherDevice
    /// The web console (a key wrapped by the owner's passkey or passphrase).
    case console
    /// A kind this build doesn't know.
    case other(String)

    public init(kind: String, holdsKey: Bool) {
        switch kind {
        case WsModel.Lockbox.OpenerKind.device: self = holdsKey ? .thisMac : .otherDevice
        case WsModel.Lockbox.OpenerKind.console: self = .console
        default: self = .other(kind)
        }
    }

    public var text: String {
        switch self {
        case .thisMac: "This Mac"
        case .otherDevice: "Another device"
        case .console: "Web console"
        case .other(let kind): LockboxCopy.words(kind)
        }
    }

    /// For VoiceOver and the inspector: who opens it, as a sentence.
    public var sentence: String {
        switch self {
        case .thisMac: "Opens on this Mac."
        case .otherDevice: "Opens on the device that asked, not this Mac."
        case .console: "Opens in the web console."
        case .other(let kind): "Opens with \(LockboxCopy.words(kind).lowercased())."
        }
    }
}

/// What a lockbox's date column means for its state.
public enum LockboxDeadline: Sendable, Hashable {
    /// Open: when the link stops working.
    case linkCloses(Date)
    /// Sealed: when the node wipes the answer if nobody opens it.
    case answerWiped(Date)
    /// Finished: nothing is coming.
    case none

    public var date: Date? {
        switch self {
        case .linkCloses(let date), .answerWiped(let date): date
        case .none: nil
        }
    }

    /// The column's help text.
    public var meaning: String {
        switch self {
        case .linkCloses: "When the link stops working"
        case .answerWiped: "When the node deletes the answer if nobody opens it"
        case .none: "Nothing is waiting"
        }
    }
}

/// One row of the Lockboxes table: a node's `lockbox.list` row joined with whether this Mac holds its key. Nothing here
/// decides access: the node refuses what its owner or opener may not do.
public struct LockboxRow: Identifiable, Sendable, Hashable {
    public let lockbox: WsModel.Lockbox
    /// This Mac holds the key (``LockboxCoordinator/holdsKey(for:)``).
    public let holdsKey: Bool
    /// The state as it stands at `now`: an open lockbox past its expiry, or a sealed one past its retention, reads
    /// expired even before the node settles the row.
    public let state: LockboxState

    public init(_ lockbox: WsModel.Lockbox, holdsKey: Bool, now: Date = .now) {
        self.lockbox = lockbox
        self.holdsKey = holdsKey
        let raw = lockbox.lockboxState
        let nowSeconds = Int64(now.timeIntervalSince1970)
        switch raw {
        case .open where lockbox.expiresAt <= nowSeconds:
            state = .expired
        case .sealed where (lockbox.sealedUntil.map { $0 <= nowSeconds } ?? false):
            state = .expired
        default:
            state = raw
        }
    }

    public var id: String { lockbox.id }

    public var title: String {
        let trimmed = lockbox.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? LockboxCopy.untitled : trimmed
    }

    public var opener: LockboxOpener { LockboxOpener(kind: lockbox.openerKind, holdsKey: holdsKey) }

    /// This Mac is the lockbox's opener and holds its key.
    public var opensHere: Bool { opener == .thisMac }

    /// An answer came in and was sealed at some point.
    public var wasSealed: Bool { lockbox.sealedAt != nil }

    public var created: Date { Date(timeIntervalSince1970: TimeInterval(lockbox.createdAt)) }

    public var deadline: LockboxDeadline {
        switch state {
        case .open: return .linkCloses(Date(timeIntervalSince1970: TimeInterval(lockbox.expiresAt)))
        case .sealed:
            guard let until = lockbox.sealedUntil else { return .none }
            return .answerWiped(Date(timeIntervalSince1970: TimeInterval(until)))
        case .collected, .revoked, .expired, .lost, .other: return .none
        }
    }

    public var closed: Date? { lockbox.closedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    public var sealed: Date? { lockbox.sealedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    // MARK: State in words

    public var stateLabel: String {
        switch state {
        case .open: "Waiting"
        case .sealed: opensHere ? "Ready to open" : "Answered"
        case .collected: "Collected"
        case .revoked: "Revoked"
        case .expired: "Expired"
        case .lost: "Lost"
        case .other(let raw): LockboxCopy.words(raw)
        }
    }

    public var tone: LockboxTone {
        switch state {
        case .open: .info
        case .sealed: opensHere ? .ok : .info
        case .collected, .revoked, .expired: .neutral
        case .lost: .warn
        case .other: .neutral
        }
    }

    /// One or two sentences for the inspector: where it stands and what happens next.
    public var stateDetail: String {
        switch state {
        case .open:
            "The link works and nothing has been sent yet. You'll be told here when the answer arrives."
        case .sealed:
            switch opener {
            case .thisMac:
                "The answer is in, sealed so only this Mac can open it. Open it, then delete it from the server."
            case .console:
                "The answer is in, sealed for the web console. Open it there."
            case .otherDevice, .other:
                "The answer is in, sealed for the device that asked. Only that device can open it."
            }
        case .collected:
            "The answer was opened and deleted from the server."
        case .revoked:
            "The request was withdrawn. The link no longer works, and any answer was discarded."
        case .expired:
            wasSealed
                ? "Nobody opened the answer in time, so the server deleted it."
                : "The link stopped working before anyone answered."
        case .lost:
            "The server restarted while it held the answer, so the answer is gone. Send the request again."
        case .other:
            "The server reports a state this version of Vaulthalla doesn't know."
        }
    }

    // MARK: What can be done

    /// Sealed, and this Mac holds the key.
    public var canOpen: Bool { state == .sealed && opensHere }
    /// Open or sealed: withdraw the request (discarding any answer).
    public var canRevoke: Bool { state == .open || state == .sealed }
    /// Finished: remove the row.
    public var canDelete: Bool { state.isTerminal }
    /// Lost or expired: ask again with the same questions.
    public var canSendAgain: Bool { state == .lost || state == .expired }
    /// Still in play: the link works or an answer waits.
    public var isLive: Bool { state == .open || state == .sealed }

    // MARK: Sorting and filtering

    public var sortTitle: String { title.lowercased() }
    /// Sealed first (something to do), then open, then finished ones.
    public var sortState: Int {
        switch state {
        case .sealed: opensHere ? 0 : 1
        case .open: 2
        case .lost: 3
        case .expired: 4
        case .revoked: 5
        case .collected: 6
        case .other: 7
        }
    }
    /// Finished lockboxes sort after every date.
    public var sortDeadline: Double { deadline.date?.timeIntervalSince1970 ?? .greatestFiniteMagnitude }
    public var sortCreated: Int64 { lockbox.createdAt }
    public var sortOpener: String { opener.text }

    public var searchText: String {
        [title, stateLabel, opener.text, lockbox.id].joined(separator: " ").lowercased()
    }

    /// The row as VoiceOver reads it.
    public var accessibilityLabel: String {
        "\(title), \(stateLabel). \(opener.sentence)"
    }

    /// Rows for a list: newest first, filtered by `filter` (case-insensitive, over title, state, opener and id).
    public static func rows(_ lockboxes: [WsModel.Lockbox], held: Set<String>, filter: String = "",
                            now: Date = .now) -> [LockboxRow] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return lockboxes
            .map { LockboxRow($0, holdsKey: held.contains($0.id), now: now) }
            .filter { needle.isEmpty || $0.searchText.contains(needle) }
            .sorted { $0.sortCreated > $1.sortCreated }
    }
}
