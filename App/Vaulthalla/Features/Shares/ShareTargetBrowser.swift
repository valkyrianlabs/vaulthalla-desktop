import SwiftUI
import VHContract
import VHNodes

/// Browses a vault with `fs.dir.list` to pick the file or folder to share. Double-click opens a folder.
struct ShareTargetBrowser: View {
    var queries: NodeQueries
    var vaultID: Int64
    @Binding var folder: String
    @Binding var target: ShareLinkDraft.Item?

    var body: some View {
        let listing = queries.query(Ws.Fs.Dir.List.self, .init(vaultID: vaultID, path: folder))
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button("Enclosing Folder", systemImage: "chevron.up") { folder = Self.parent(of: folder) }
                    .labelStyle(.iconOnly)
                    .disabled(folder == "/")
                    .help("Enclosing folder")
                Text(folder)
                    .font(.secondaryCode)
                    .foregroundStyle(.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 0)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    switch listing.state {
                    case .idle, .loading:
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, minHeight: 60)
                    case .failed(let error):
                        InlineProblem(error: error, subject: "this folder")
                            .padding(8)
                    case .loaded(let value, _):
                        let here = ShareLinkDraft.Item(vaultID: vaultID, entryID: value.entry.id, path: value.path,
                                                       name: folder == "/" ? value.vault : value.entry.name, isDirectory: true,
                                                       size: value.entry.sizeBytes)
                        row(here, title: folder == "/" ? "The whole vault" : "This folder", icon: "folder.fill",
                            emphasized: true)
                        ForEach(value.files.filter { !$0.isSystem }.sorted(by: Self.order), id: \.id) { entry in
                            let isDirectory = entry.type == WsModel.FsEntry.TypeValue.directory
                            row(ShareLinkDraft.Item(vaultID: vaultID, entryID: entry.id, path: entry.path, name: entry.name,
                                                    isDirectory: isDirectory, size: entry.sizeBytes),
                                title: entry.name, icon: isDirectory ? "folder" : "doc")
                                .onTapGesture(count: 2) {
                                    if isDirectory { folder = entry.path }
                                }
                        }
                    }
                }
                .padding(4)
            }
            .frame(height: 170)
            .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(.line) }
            Text(target.map { "Sharing \($0.isDirectory ? "folder" : "file") \($0.path)" }
                 ?? "Select a file or folder. Double-click a folder to open it.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .observing(listing)
    }

    private func row(_ candidate: ShareLinkDraft.Item, title: String, icon: String, emphasized: Bool = false) -> some View {
        let selected = target == candidate
        return HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(candidate.isDirectory ? Color.accentText : Color.fgSubtle)
                .frame(width: 18)
            Text(title)
                .fontWeight(emphasized ? .medium : .regular)
                .foregroundStyle(.fg)
                .lineLimit(1)
            Spacer(minLength: 0)
            if candidate.isDirectory && !emphasized {
                Image(systemName: "chevron.forward")
                    .font(.eyebrowText)
                    .foregroundStyle(.fgFaint)
            }
        }
        .font(.bodyText)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(selected ? Color.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { target = candidate }
    }

    private static func order(_ a: WsModel.FsEntry, _ b: WsModel.FsEntry) -> Bool {
        let aDir = a.type == WsModel.FsEntry.TypeValue.directory
        let bDir = b.type == WsModel.FsEntry.TypeValue.directory
        if aDir != bDir { return aDir }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    private static func parent(of path: String) -> String {
        var parts = path.split(separator: "/")
        guard !parts.isEmpty else { return "/" }
        parts.removeLast()
        return "/" + parts.joined(separator: "/")
    }
}
