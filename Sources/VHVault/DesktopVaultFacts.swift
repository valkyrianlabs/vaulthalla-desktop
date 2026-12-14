public import VHPreview

/// The info sidebar's facts for a Desktop-held vault, from what this Mac's engine knows locally (``DesktopVaultTree``),
/// in the terms the server-backed sidebar uses (VHNodes' `FileInfoFacts`) wherever the fact is the same. Only what the
/// manifest records: a missing time or size is left out, never guessed, and what only a server can say (when an entry
/// was created and by whom, sharing, photo and media details) isn't listed at all.
public enum DesktopVaultFacts {
    /// Who keeps and reads the vault: no server can.
    public static let keptBy = "This Mac"
    /// A file's bytes: the app reads the vault through its own engine, which keeps no copy of file contents.
    public static let notDownloaded = "No, its contents are in the vault's storage"

    /// One selected entry, or the open folder when nothing is selected. `kind`: the display kind (the app's, as its
    /// browser names kinds); the vault root is named here.
    public static func item(_ item: DesktopVaultTree.Item, in tree: DesktopVaultTree, kind: String,
                            vault: String) -> [FileInfoFact] {
        let isRoot = item.uid == tree.rootUID
        var facts = [FileInfoFact("Kind", .text(isRoot ? "Vault root" : kind))]
        if item.isDirectory {
            let totals = tree.totals(of: item.uid) ?? DesktopVaultTree.Totals()
            facts.append(.init("Size", .bytes(Int64(clamping: totals.bytes))))
            facts.append(.init("Contains", .text(items(totals.children))))
            if totals.folders > 0 {
                facts.append(.init("In all", .text("\(count(totals.files, "file")) in \(count(totals.folders, "folder"))")))
            }
        } else if let size = item.size {
            facts.append(.init("Size", .bytes(Int64(clamping: size))))
        }
        if item.kind == .symlink, let target = item.target, !target.isEmpty {
            facts.append(.init("Links to", .text(target)))
        }
        if let modified = item.modified { facts.append(.init("Modified", .date(modified))) }
        if item.kind == .file {
            facts.append(.init("On this Mac", .text(notDownloaded)))
            if let stored = item.storedSize { facts.append(.init("Encrypted size", .bytes(Int64(clamping: stored)))) }
            if item.keyVersion > 0 { facts.append(.init("Sealed with", .text("Vault key version \(item.keyVersion)"))) }
        }
        facts.append(.init("Path", .text(tree.path(of: item.uid))))
        facts += place(vault: vault)
        return facts
    }

    /// Several selected entries. The total counts each byte once: an entry inside a selected folder (a search can
    /// select both) is in that folder's total already. `folder`: the folder they were selected in, nil for search
    /// results (they can be anywhere).
    public static func selection(_ selected: [DesktopVaultTree.Item], in tree: DesktopVaultTree, folder: String?,
                                 vault: String) -> [FileInfoFact] {
        let uids = Set(selected.map(\.uid))
        let folders = selected.count { $0.isDirectory }
        var bytes: UInt64 = 0
        for item in selected where !tree.ancestry(of: item.uid).dropLast().contains(where: { uids.contains($0.uid) }) {
            bytes &+= item.isDirectory ? (tree.totals(of: item.uid)?.bytes ?? 0) : (item.size ?? 0)
        }
        var text = items(selected.count)
        if folders > 0 { text += folders == 1 ? " (1 folder)" : " (\(folders.formatted()) folders)" }
        var facts = [FileInfoFact("Selected", .text(text)), FileInfoFact("Total size", .bytes(Int64(clamping: bytes)))]
        if let folder { facts.append(.init("In", .text(folder))) }
        return facts + place(vault: vault)
    }

    static func items(_ n: Int) -> String { n == 1 ? "1 item" : "\(n.formatted()) items" }

    private static func count(_ n: Int, _ noun: String) -> String { n == 1 ? "1 \(noun)" : "\(n.formatted()) \(noun)s" }

    private static func place(vault: String) -> [FileInfoFact] {
        [FileInfoFact("Vault", .text(vault)), FileInfoFact("Kept by", .text(keptBy))]
    }
}
