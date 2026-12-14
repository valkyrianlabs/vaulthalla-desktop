public import VHContract
public import VHReplica

extension FinderItemKind {
    /// From `FsEntry.type`: a type a newer daemon adds counts as a file unless it carries folder counts.
    init(entry: WsModel.FsEntry) {
        switch entry.type {
        case WsModel.FsEntry.TypeValue.directory: self = .directory
        case WsModel.FsEntry.TypeValue.symlink: self = .symlink
        case WsModel.FsEntry.TypeValue.file: self = .file
        default: self = entry.fileCount != nil || entry.subdirectoryCount != nil ? .directory : .file
        }
    }
}

/// Items from the daemon's entries (`FsEntry`), as ``VaultReplica`` lists and writes them.
extension FinderItem {
    /// A listed entry. `parent` is the listed folder's id, used when the entry doesn't name its parent.
    public init(entry: WsModel.FsEntry, parent: Int64?) {
        let kind = FinderItemKind(entry: entry)
        self.init(entryID: entry.id, parentEntryID: entry.parentID ?? parent, name: entry.name,
                  path: Self.normalize(entry.path), kind: kind,
                  size: kind == .file ? entry.sizeBytes : 0, createdAt: entry.createdAt, updatedAt: entry.updatedAt,
                  contentVersion: kind == .file ? entry.contentVersion : nil, metadataVersion: entry.metadataVersion,
                  symlinkTarget: kind == .symlink ? entry.target : nil, isHidden: entry.isHidden)
    }

    /// An entry from `fs.metadata`, a listing's own folder or a write's answer: the base members only, so the kind
    /// comes from the caller (`known`), else from whether the entry has a content version (only files do).
    public init(base: WsModel.FsEntryBase, known: FinderItemKind? = nil) {
        let kind = known ?? (base.contentVersion != nil ? .file : .directory)
        self.init(entryID: base.id, parentEntryID: base.parentID, name: base.name,
                  path: Self.normalize(base.path), kind: kind,
                  size: kind == .file ? base.sizeBytes : 0, createdAt: base.createdAt, updatedAt: base.updatedAt,
                  contentVersion: kind == .file ? base.contentVersion : nil, metadataVersion: base.metadataVersion,
                  isHidden: base.isHidden)
    }
}
