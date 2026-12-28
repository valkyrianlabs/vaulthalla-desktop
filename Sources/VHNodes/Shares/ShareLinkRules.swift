import Foundation
public import VHContract

// What a share link can be, in the same words as the web console's dialog (web/src/features/shares: shareMeta.ts,
// addresses.ts, linkAddress.ts). Nothing here decides access: the server checks every create, change and use.

/// What people get with a link. The raw value is the contract's link type.
public enum ShareGives: String, CaseIterable, Identifiable, Hashable, Sendable {
    case download, access, upload

    public var id: Self { self }

    public func title(isDirectory: Bool) -> String {
        switch self {
        case .download: "Just the download"
        case .access: isDirectory ? "Browse and download" : "Look at it, then download"
        case .upload: "Let people upload"
        }
    }

    public func summary(isDirectory: Bool) -> String {
        switch self {
        case .download: isDirectory ? "The whole folder as one ZIP file. No list of what is in it." : "The file, and nothing else."
        case .access:
            isDirectory ? "They look through the folder and take what they like."
                : "A page that shows the file and has a download button."
        case .upload: "They put files into the folder. They don’t see what is in it."
        }
    }

    public var systemImage: String {
        switch self {
        case .download: "arrow.down.circle"
        case .access: "eye"
        case .upload: "tray.and.arrow.down"
        }
    }

    /// The seeded vault role that fits it.
    public var roleName: String {
        switch self {
        case .download: "share_download_only"
        case .access: "share_browse_download"
        case .upload: "share_upload_dropbox"
        }
    }

    public var foldersOnly: Bool { self == .upload }

    /// The contract's operation names.
    public func operations(isDirectory: Bool) -> [String] {
        switch self {
        case .upload: ["upload"]
        case .download: isDirectory ? ["metadata", "list", "download"] : ["metadata", "download"]
        case .access: isDirectory ? ["metadata", "list", "preview", "download"] : ["metadata", "preview", "download"]
        }
    }

    /// What happens when somebody opens the link.
    public func whatTheySee(named: Bool, isDirectory: Bool) -> String {
        let zip = isDirectory ? ", as one ZIP file" : ""
        let then = switch self {
        case .download: named ? "the download starts\(zip)." : "the download starts as soon as they open the link\(zip)."
        case .upload: "they get a page to drop files into. They don’t see what is already there."
        case .access:
            isDirectory ? "they can look through the folder and download what they like."
                : "they see the file on a page, with a button to download it."
        }
        return named ? "They enter their email address and the code the server sends there. Then \(then)"
            : then.prefix(1).uppercased() + then.dropFirst()
    }
}

/// Email addresses as people type and paste them: one or several, separated by commas, semicolons, spaces or new lines,
/// and "Alex Smith <alex@example.com>" as mail programs copy them.
public enum ShareRecipients {
    public static func isAddress(_ text: String) -> Bool {
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        let banned = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"(),:;\\"))
        return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty && text.rangeOfCharacter(from: banned) == nil
    }

    /// The addresses in it, each once and in lower case, and the words that are none.
    public static func read(_ text: String) -> (emails: [String], rest: [String]) {
        let bare = text.replacing(/[^,;\n<>]*<([^<>]*)>/) { " \($0.output.1) " }
        var emails: [String] = [], rest: [String] = []
        for word in bare.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }).map(String.init) {
            if isAddress(word) { emails = adding([word.lowercased()], to: emails) } else { rest.append(word) }
        }
        return (emails, rest)
    }

    public static func adding(_ more: [String], to list: [String]) -> [String] {
        more.reduce(into: list) { all, email in if !all.contains(email) { all.append(email) } }
    }

    /// "alex@example.com and 2 more". Links made before the server kept addresses have none until somebody uses them.
    public static func summary(of share: WsModel.ShareLink) -> String {
        guard share.accessMode == WsModel.ShareLink.AccessMode.emailValidated else { return "Anyone with the link" }
        guard let all = share.recipients else { return "Only people you named" }  // an older server doesn't say who
        guard let first = all.compactMap(\.email).first else {
            return all.count == 1 ? "One named person" : "\(all.isEmpty ? "No" : all.count.formatted()) named people"
        }
        return all.count > 1 ? "\(first) and \((all.count - 1).formatted()) more" : first
    }
}
