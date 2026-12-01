import Foundation
import VHLockbox

/// What the Lockboxes section says, in one place, so the views stay thin and the tests read the same words.
public enum LockboxCopy {
    public static let sectionTitle = "Lockboxes"
    public static let untitled = "Untitled lockbox"

    // MARK: Empty state

    public static let emptyTitle = "No lockboxes yet"
    /// Two sentences: what a lockbox is, and why the server can't read it.
    public static let emptyMessage = "A lockbox is a one-time link that asks someone for a password, key or other "
        + "secret. What they type is sealed so only this Mac can open it: the server holds it but can never read it."
    public static let newLockbox = "New Lockbox…"

    // MARK: The issued link

    public static func issuedHeadline(_ title: String) -> String { "“\(title)” is ready. Copy the link now" }
    public static let issuedOnce = "The link is shown only once, and it opens only on this Mac: the key that unseals "
        + "the answer never leaves it."
    public static let issuedNoOrigin = "This is the link's path: put the address of the node's web console in front of "
        + "it. Desktop learns that address only from the node's email settings, which only super admins can read."
    public static let copyLink = "Copy Link"
    public static let copyMessage = "Copy Message"

    /// A short message ready to paste into an email or chat. `until` is the formatted expiry, when known.
    public static func shareMessage(title: String, from: String, link: String, until: String?) -> String {
        var lines = [
            "Hi, could you send me \(title.firstLowercased) through this secure link?",
            "",
            link,
            "",
            "It works once. What you type is sealed in your browser so only I can open it.",
        ]
        if let until { lines.append("The link works until \(until).") }
        let signer = from.trimmingCharacters(in: .whitespacesAndNewlines)
        if !signer.isEmpty { lines += ["", signer] }
        return lines.joined(separator: "\n")
    }

    // MARK: Confirmations

    public static func purgeTitle(_ title: String) -> String { "Delete “\(title)” from the server?" }
    public static func purgeMessage(node: String) -> String {
        "Copy what you need first. Afterwards the answers are gone from \(node), and this Mac doesn't keep them either."
    }
    public static let purgeConfirm = "Delete from Server"
    public static let closeWithoutDeleting = "Close Without Deleting"
    public static func keptUntil(_ until: String?) -> String {
        guard let until else { return "The server keeps the sealed answer until you delete it." }
        return "The server keeps the sealed answer until \(until) unless you delete it."
    }

    public static func revokeTitle(_ title: String) -> String { "Revoke “\(title)”?" }
    public static func revokeMessage(sealed: Bool) -> String {
        sealed
            ? "The answer that came in is discarded without being opened, and the link stops working for good."
            : "The link stops working for good. Anyone who opens it is told it was withdrawn."
    }
    public static let revokeConfirm = "Revoke"

    public static func deleteTitle(_ title: String) -> String { "Remove “\(title)” from the list?" }
    public static let deleteMessage = "It is removed from the server's list. Nothing else changes: it can't be opened anyway."
    public static let deleteConfirm = "Remove"

    // MARK: Opening

    /// What the Touch ID or password prompt says (macOS puts it after “Vaulthalla is trying to”).
    public static func openReason(_ title: String) -> String { "open the lockbox “\(title)”" }
    public static let concealed = "••••••••"
    public static func missing(_ labels: [String]) -> String {
        "They left \(labels.map { "“\($0)”" }.joined(separator: ", ")) empty, though you marked "
            + (labels.count == 1 ? "it" : "them") + " required."
    }
    public static let nothingAnswered = "They sent the form without filling anything in."

    // MARK: Save to 1Password

    public static let saveToOnePassword = "Save to 1Password…"
    public static let onePasswordNotSetUp = "1Password isn't set up"
    public static let onePasswordNotSetUpDetail = "Choose your 1Password account in Settings → 1Password (the same "
        + "account Recovery Keys uses), then save again."
    public static let onePasswordConnecting = "Connecting to 1Password… approve with Touch ID if it asks."
    public static let onePasswordNoVaults = "This 1Password account shows no vaults to save to."
    public static let onePasswordPreviewFooter = "Values stay hidden here. 1Password gets a regular item: Vaulthalla "
        + "adds no tag, section or note of its own."
    public static let onePasswordReadOnlyHint = "1Password doesn't say which vaults you may write to: saving into a "
        + "read-only vault fails and changes nothing."
    public static func savedToOnePassword(title: String, vault: String) -> String {
        "Saved to 1Password as “\(title)” in \(vault)."
    }
    public static func savedNextStep(node: String) -> String {
        "The sealed answer is still on \(node). Delete it from the server now that 1Password has it?"
    }
    public static let keepOnServer = "Keep on Server"

    // MARK: Failures

    /// A flow failure in plain words: each case says one thing.
    public static func problem(_ error: LockboxFlowError) -> LockboxProblem {
        switch error {
        case .unavailable:
            return .init(.warn, "This node doesn't offer lockboxes",
                         "It needs Vaulthalla 1.30 or newer. Nothing was changed.")
        case .template(let invalid):
            return .init(.warn, "The request isn't complete", templateProblem(invalid))
        case .key(.unusable(let why)):
            return .init(.danger, "This Mac couldn't make a key",
                         "Nothing was created on the node. (\(why))")
        case .keyStore(let failure, let revoked):
            return keyStoreProblem(failure, revoked: revoked)
        case .node(let error):
            return .init(.danger, "The node refused", error.message)
        case .nodeMismatch(let why):
            return .init(.danger, "The node's answer didn't match the request",
                         "\(why.firstUppercased). The lockbox was withdrawn so its link can't be used.")
        case .notThisMac:
            return .init(.info, "This Mac can't open it",
                         "Only the device that asked holds the key. It was made on another device or in the web console, "
                             + "or it was already finished here.")
        case .notFound:
            return .init(.warn, "The node no longer has this lockbox", "It may have been removed from another device.")
        case .gone(let state):
            return goneProblem(state)
        case .notSealed:
            return .init(.info, "Nothing to open yet", "No answer has come in. You'll be told when it does.")
        case .templateMismatch:
            return .init(.danger, "The question was changed",
                         "The answer was sealed for a different request than the one this Mac sent, so it wasn't "
                             + "opened. Don't trust it: revoke the lockbox and ask again.")
        case .cancelled:
            return .init(.info, "Opening cancelled", "Nothing changed. Open it again when you're ready.")
        case .keyUnavailable(let why):
            return .init(.warn, "This Mac's key couldn't be used",
                         "Unlock the Mac and try again. If it keeps failing, the key is gone and the lockbox can't "
                             + "be opened here. (\(why))")
        case .envelopeInvalid(let why):
            return .init(.danger, "The answer couldn't be opened",
                         "It is damaged, or it wasn't sealed for this Mac's key. (\(why))")
        case .answersInvalid:
            return .init(.danger, "The answer doesn't fit the request",
                         "It opened, but what's inside doesn't match the fields you asked for, so it isn't shown.")
        }
    }

    static func templateProblem(_ invalid: LockboxTemplate.Invalid) -> String {
        switch invalid {
        case .title: "Give it a title of up to \(LockboxTemplate.maxTitle) characters."
        case .from: "Keep “From” to \(LockboxTemplate.maxFrom) characters."
        case .message: "Keep the message to \(LockboxTemplate.maxMessage) characters."
        case .fieldCount: "Ask for between 1 and \(LockboxTemplate.maxFields) fields."
        case .label(let index), .fieldMalformed(let index), .fieldID(let index):
            "Field \(index + 1) needs a label of up to \(LockboxTemplate.maxLabel) characters."
        case .hint(let index): "Keep the hint of field \(index + 1) to \(LockboxTemplate.maxHint) characters."
        case .tooLarge: "The request is too long. Shorten the message or ask for fewer fields."
        case .empty, .malformed, .duplicateKey, .unknownKey, .version, .kind, .duplicateFieldID, .flag:
            "This version of Vaulthalla made a request the node wouldn't take."
        }
    }

    private static func keyStoreProblem(_ failure: LockboxKeyStore.Failure, revoked: Bool) -> LockboxProblem {
        switch failure {
        case .corrupt:
            return .init(.danger, "This Mac's key for it is damaged",
                         "The keychain item doesn't read back, so this lockbox can't be opened here. Revoke it and ask again.")
        case .badLockboxID:
            return .init(.danger, "The node sent a lockbox this Mac can't keep a key for",
                         revoked ? "It was withdrawn." : "Revoke it from the web console.")
        case .store(let why):
            return .init(.danger, "The keychain refused",
                         (revoked ? "The lockbox was withdrawn, so no link exists that this Mac couldn't open. "
                             : "") + "(\(why))")
        }
    }

    private static func goneProblem(_ state: LockboxState) -> LockboxProblem {
        switch state {
        case .lost:
            .init(.warn, "The answer is lost", "The server restarted while it held the answer. Send the request again.")
        case .expired:
            .init(.warn, "The answer expired", "Nobody opened it in time, so the server deleted it. Send the request again.")
        case .revoked:
            .init(.info, "It was revoked", "The request was withdrawn, and any answer was discarded.")
        case .collected:
            .init(.info, "It was already opened", "The answer was opened and deleted from the server.")
        case .open, .sealed, .other:
            .init(.warn, "The answer is gone", "The server no longer has it.")
        }
    }

    /// `snake_case` or a dotted word as a label: "some_state" → "Some state".
    public static func words(_ raw: String) -> String {
        let spaced = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
        return spaced.firstUppercased
    }
}

/// A failure as the app shows it: a tone, a short title and one or two sentences.
public struct LockboxProblem: Sendable, Hashable {
    public var tone: LockboxTone
    public var title: String
    public var detail: String

    public init(_ tone: LockboxTone, _ title: String, _ detail: String) {
        self.tone = tone
        self.title = title
        self.detail = detail
    }
}

extension String {
    fileprivate var firstUppercased: String { prefix(1).uppercased() + dropFirst() }

    /// "Website login" → "website login", but "API key" and "SFTP / SSH access" stay as they are.
    fileprivate var firstLowercased: String {
        guard let first = first, first.isUppercase else { return self }
        let second = dropFirst().first
        if let second, second.isUppercase { return self }
        return first.lowercased() + dropFirst()
    }
}
