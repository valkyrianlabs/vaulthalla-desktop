import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The selected link: what people get and who they are, its limits and filters, its downloads, and its history.
struct ShareInspector: View {
    var row: ShareRow
    var node: Node
    var queries: NodeQueries
    /// The address issued for it while the screen was open; nil once the token can't be shown again.
    var link: IssuedLink?
    var updaterName: (Int64) -> String
    var onCopy: () -> Void
    var onEdit: () -> Void
    var onRotate: () -> Void
    var onRevoke: () -> Void

    private static let termWidth: CGFloat = 118

    var body: some View {
        let share = row.share
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                if row.trouble != nil {
                    Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                        Text(share.through?.message ?? "This link doesn’t open at the moment.")
                        if row.opensNowhere { Text("Choose “Change…” to let it open somewhere else.") }
                    }
                }
                if let refused = row.refused {
                    Callout(tone: .warn, systemImage: "gauge.with.dots.needle.100percent") {
                        Text(ShareQuotaText.title(refused, server: row.serverName)).fontWeight(.semibold)
                        Text(ShareQuotaText.text(refused))
                            .foregroundStyle(.fgMuted)
                            .textSelection(.enabled)
                    }
                }

                ShareInspectorSection("Shares") {
                    DefinitionList(items: [
                        ("Vault", row.vaultName),
                        ("Path", share.rootPath),
                        ("Target", row.isDirectory ? "Folder" : "File"),
                    ], monospacedValues: ["Path"], termWidth: Self.termWidth)
                }

                ShareInspectorSection("Who gets what") {
                    DefinitionList(items: access, termWidth: Self.termWidth)
                }

                ShareInspectorSection("Limits") {
                    DefinitionList(items: limits, termWidth: Self.termWidth)
                }

                if !filters.isEmpty {
                    ShareInspectorSection("File filters") {
                        DefinitionList(items: filters, termWidth: Self.termWidth)
                    }
                }

                if share.transfers != nil {
                    ShareInspectorSection("Downloads") {
                        ShareDownloadsList(shareID: share.id, queries: queries)
                    }
                }

                ShareInspectorSection("Activity") {
                    DefinitionList(items: [
                        ("Opens", share.accessCount.formatted()),
                        ("Downloads", share.downloadCount.formatted()),
                        ("Uploads", share.uploadCount.formatted()),
                        ("Last access", Format.moment(iso: share.lastAccessedAt) ?? "Never"),
                    ], termWidth: Self.termWidth)
                }

                ShareInspectorSection("History") {
                    DefinitionList(items: history, monospacedValues: ["ID"], termWidth: Self.termWidth)
                }
            }
            .padding(16)
        }
    }

    // MARK: Parts

    private var header: some View {
        let share = row.share
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ShareGlyph(isDirectory: row.isDirectory, state: row.state, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.fg)
                        .lineLimit(2)
                    StatusBadge(label: row.trouble ?? row.state.label, tone: row.trouble == nil ? row.state.tone : .warn)
                }
            }
            if let description = share.description, !description.isEmpty {
                Text(description)
                    .font(.callout)
                    .foregroundStyle(.fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let link {
                IssuedLinkField(link: link)
            }
            HStack(spacing: 8) {
                Button("Copy Link", systemImage: "doc.on.doc", action: onCopy)
                    .disabled(link == nil)
                    .help(link == nil
                          ? "A link’s address is only shown when it is made. Replace the link to get a new one."
                          : "Copy the link")
                if row.state != .revoked {
                    Button("Change…", action: onEdit)
                    Button("Replace Link…", action: onRotate)
                    Button("Revoke…", role: .destructive, action: onRevoke)
                }
            }
            .controlSize(.small)
            if row.state == .revoked {
                Text("A revoked link can't be changed or opened again.")
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
            }
        }
    }

    private var access: [(term: String, value: String)] {
        let share = row.share
        let named = share.accessMode == WsModel.ShareLink.AccessMode.emailValidated
        let known = share.recipients?.compactMap(\.email) ?? []
        var items: [(term: String, value: String)] = [
            ("They get", row.kindTitle),
            ("Who", known.count > 1 ? known.joined(separator: ", ") : row.accessTitle),
            ("Opens at", share.through?.title ?? node.displayName),
            ("Allows", row.operations.capitalizedFirst),
        ]
        if let gives = row.gives {
            items.append(("They see", gives.whatTheySee(named: named, isDirectory: row.isDirectory)))
        }
        if ShareOperation.decode(share.allowedOps).contains(.upload) {
            items.append(("Duplicates", Self.duplicatePolicy(share.duplicatePolicy)))
        }
        return items
    }

    private var limits: [(term: String, value: String)] {
        let share = row.share
        var items: [(term: String, value: String)] = [
            ("Expires", share.expiresAt.map { Format.moment(iso: $0) ?? $0 } ?? "Never"),
            ("Downloads", share.maxDownloads.map { "\(share.downloadCount.formatted()) of \($0.formatted())" }
                ?? "No limit"),
        ]
        if let files = share.maxUploadFiles { items.append(("Upload files", files.formatted())) }
        if let size = share.maxUploadSizeBytes { items.append(("Per file", Format.bytes(size))) }
        if let total = share.maxUploadTotalBytes { items.append(("Upload total", Format.bytes(total))) }
        return items
    }

    private var filters: [(term: String, value: String)] {
        let share = row.share
        var items: [(term: String, value: String)] = []
        if !share.allowedMimeTypes.isEmpty { items.append(("Allowed types", share.allowedMimeTypes.joined(separator: ", "))) }
        if !share.blockedMimeTypes.isEmpty { items.append(("Blocked types", share.blockedMimeTypes.joined(separator: ", "))) }
        if !share.allowedExtensions.isEmpty { items.append(("Allowed ext.", share.allowedExtensions.joined(separator: ", "))) }
        if !share.blockedExtensions.isEmpty { items.append(("Blocked ext.", share.blockedExtensions.joined(separator: ", "))) }
        return items
    }

    private var history: [(term: String, value: String)] {
        let share = row.share
        var items: [(term: String, value: String)] = [
            ("Created", "\(Format.moment(iso: share.createdAt) ?? share.createdAt) by \(row.creatorName)"),
        ]
        if share.updatedAt != share.createdAt {
            let by = share.updatedBy.map { " by \(updaterName($0))" } ?? ""
            items.append(("Updated", "\(Format.moment(iso: share.updatedAt) ?? share.updatedAt)\(by)"))
        }
        if let disabled = share.disabledAt {
            items.append(("Disabled", Format.moment(iso: disabled) ?? disabled))
        }
        if let revoked = share.revokedAt {
            let by = share.revokedBy.map { " by \(updaterName($0))" } ?? ""
            items.append(("Revoked", "\(Format.moment(iso: revoked) ?? revoked)\(by)"))
        }
        items.append(("ID", share.id))
        return items
    }

    private static func duplicatePolicy(_ policy: String) -> String {
        switch policy {
        case WsModel.ShareLink.DuplicatePolicy.reject: "Refuse a file that exists"
        case WsModel.ShareLink.DuplicatePolicy.rename: "Rename the new file"
        case WsModel.ShareLink.DuplicatePolicy.overwrite: "Overwrite"
        default: Format.words(policy)
        }
    }
}

/// The issued address as a compact copyable field.
private struct IssuedLinkField: View {
    var link: IssuedLink

    var body: some View {
        Text(link.text)
            .font(.caption.monospaced())
            .foregroundStyle(.accentText)
            .lineLimit(2)
            .truncationMode(.middle)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.accentSoft, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(.accentLine)
            }
    }
}

/// A titled group in the inspector.
struct ShareInspectorSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.fgSubtle)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
