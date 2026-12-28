#if DEBUG
import Foundation
import VHContract
import VHTransport

/// PREVIEW DATA, DEBUG only: uploads onto taken names. `-VHDebugReplace one|earlier|same|many` asks about generated
/// files in a temporary folder; a file's name says what the pretended server knows of it.
nonisolated enum ReplacePreviewData {
    static func files(_ scene: String) -> [VaultLanes.UploadFile] {
        let names = switch scene {
        case "earlier": ["Budget earlier (preview).xlsx"]
        case "same": ["Budget same (preview).xlsx"]
        case "many": ["Budget (preview).xlsx", "Letter same (preview).pages", "Notes earlier (preview).txt",
                      "Plan older (preview).pdf", "Photos folder (preview)", "New (preview).txt"]
        default: ["Budget (preview).xlsx"]
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "vh-replace-debug-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return names.map { name in
            let source = folder.appending(path: name)
            try? Data(count: 48_200).write(to: source)
            return .init(source: source, relativePath: name, size: 48_200)
        }
    }

    /// `-VHDebugReplaceLost YES`: a vault without a trash, and somebody who asked not to be asked.
    private static var isLost: Bool { UserDefaults.standard.bool(forKey: "VHDebugReplaceLost") }

    static func answer(_ command: WsCommand, _ payload: some Sendable) throws(WsError) -> Any? {
        if command == .fsReplaceAskGet { return Ws.Fs.Replace.Ask.Get.Response(ask: !isLost, vaults: isLost ? [.init(vaultID: 1, vaultName: "Family (preview)")] : []) }
        if command == .fsReplaceAskSet { return Ws.Fs.Replace.Ask.Set.Response(ask: false) }
        guard command == .fsReplaceCheck else { return nil }
        guard let p = payload as? Ws.Fs.Replace.Check.Payload else { throw .invalid("Bad payload.") }
        let now = Int64(Date.now.timeIntervalSince1970)
        return Ws.Fs.Replace.Check.Response(files: p.files.map { file in
            let name = file.name
            let isFolder = name.contains("folder")
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            let same: String? = file.digest?.wrapped == nil ? nil
                : name.contains("same") ? WsModel.ReplaceCheck.Same.now
                : name.contains("earlier") ? WsModel.ReplaceCheck.Same.earlier : nil
            return .init(name: name, there: name.hasPrefix("New") ? WsModel.ReplaceCheck.There.nothing
                            : isFolder ? WsModel.ReplaceCheck.There.folder : WsModel.ReplaceCheck.There.file,
                         contentVersion: isFolder ? nil : "\"preview\"", sizeBytes: isFolder ? nil : name.contains("same") ? file.sizeBytes : 51_900,
                         storedAt: now - 86_400, modifiedAt: isFolder ? nil : now - 90_000, mayReplace: !isFolder,
                         refusal: isFolder ? "a folder has this name" : nil, comparable: !isFolder, same: same,
                         sameSince: same == WsModel.ReplaceCheck.Same.earlier ? now - 9 * 86_400 : nil,
                         tooLarge: name.contains("large"), older: name.contains("older"), freeName: ext.isEmpty ? "\(stem) (2)" : "\(stem) (2).\(ext)")
        }, kept: isLost ? Ws.Fs.Replace.Check.Response.Kept.nothing : Ws.Fs.Replace.Check.Response.Kept.trash, keptSeconds: isLost ? 0 : 86_400,
            lowSpace: false, ask: true, asks: !isLost, mayKeepVersions: true)
    }
}
#endif
