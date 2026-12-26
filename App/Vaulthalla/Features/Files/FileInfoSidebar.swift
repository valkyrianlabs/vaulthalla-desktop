import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import VHContract
import VHNodes
import VHPreview
import VHTransport

/// The info sidebar's state for one node's browser: the media and photo details the node already gave (by file
/// content, so a file selected again isn't asked twice) and the sidebar's own preview renders (its own store, so it never takes the
/// views' viewport away from them).
@Observable
final class FileInfoModel {
    enum Details: Equatable {
        case loading
        /// The node is still reading the file.
        case pending
        case loaded([FileInfoFact])
        /// The node can't describe it (no helper for a camera RAW, say), or this account may not ask (the media probe
        /// needs download permission).
        case unavailable
        /// The server reads them from the file, which is only in the vault's buckets.
        case notOnServer
    }

    private(set) var details: [String: Details] = [:]
    /// Bumped when a preview render arrives, so the sidebar redraws.
    private(set) var renderArrivals = 0

    @ObservationIgnored let renders: ThumbnailStore
    @ObservationIgnored private let lanes: any FileLaneService

    init(lanes: any FileLaneService) {
        self.lanes = lanes
        renders = ThumbnailStore(lanes: lanes, capacity: 16)
        renders.onChange = { [weak self] _ in self?.renderArrivals += 1 }
    }

    static func key(_ item: FileItem, vaultID: Int64) -> String {
        // Asked again once the server has the file.
        "\(vaultID)\u{1F}\(item.contentSignature)\(item.isInBucketsOnly ? "\u{1F}absent" : "")"
    }

    func details(for item: FileItem, vaultID: Int64) -> Details? {
        details[Self.key(item, vaultID: vaultID)]
    }

    /// Asks the node for the file's `kind` of details while the calling task runs (the sidebar's, so it ends when the
    /// selection moves on or the sidebar closes). A file the node is still reading is asked again with backoff. One
    /// that is only in the buckets is asked about once: the server gives what it knows already and downloads nothing.
    func loadDetails(_ item: FileItem, _ kind: FileDetails, vaultID: Int64) async {
        let key = Self.key(item, vaultID: vaultID)
        switch details[key] {
        case .loaded, .unavailable, .notOnServer: return
        default: break
        }
        details[key] = .loading
        for attempt in 0..<10 {
            do throws(TransferError) {
                switch try await lanes.mediaProbe(vaultID: vaultID, path: item.path.rawValue, kind: kind.artifactKind) {
                case .ready(let data):
                    details[key] = kind.facts(from: data).map(Details.loaded) ?? .unavailable
                    return
                case .unavailable:
                    details[key] = item.isInBucketsOnly ? .notOnServer : .unavailable
                    return
                case .pending where item.isInBucketsOnly:
                    details[key] = .notOnServer
                    return
                case .pending(let retryAfter):
                    details[key] = .pending
                    let seconds = min(5, max(1, retryAfter ?? 1) * (attempt + 1))
                    try? await Task.sleep(for: .seconds(seconds))
                }
            } catch {
                // Cancelled or unreachable now: asked again when the file is next selected. Refused: final.
                details[key] = Task.isCancelled || error.isRetryable || error == .cancelled ? nil : .unavailable
                return
            }
            if Task.isCancelled {
                details[key] = nil
                return
            }
        }
        details[key] = nil
    }
}

/// The Files info sidebar: a preview and the facts the node gives about the selection, or the open folder when
/// nothing is selected. Read-only: nothing in it takes keyboard focus or touches the selection.
struct FileInfoSidebar: View {
    var subject: FileInfoSubject
    /// The listing's entry for the open folder, and how many entries it holds.
    var folderEntry: WsModel.FsEntryBase?
    var folderEntries: Int
    var folder: VaultPath
    var vaultID: Int64
    var vaultName: String
    var nodeName: String
    var width: CGFloat
    var info: FileInfoModel
    var thumbnails: ThumbnailStore
    var queries: NodeQueries

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                preview
                header
                if !facts.isEmpty {
                    ShareInspectorSection("Information") { FileInfoFactList(facts: facts) }
                }
                // The listing says it of every file of a vault with buckets, on a server that knows.
                if case .item(let item) = subject, item.entry.onDisk != nil {
                    FileWhereaboutsSection(item: item, vaultID: vaultID, queries: queries)
                }
                if case .item(let item) = subject, let kind = FileInfoFacts.details(item) {
                    detailsSection(item, kind)
                        .task(id: FileInfoModel.key(item, vaultID: vaultID)) {
                            await info.loadDetails(item, kind, vaultID: vaultID)
                        }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(.surface1)
        .focusable(false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Info")
        .task(id: renderRequest) { requestRender() }
        .onDisappear { info.renders.stop(ObjectIdentifier(info)) }
    }

    // MARK: Preview

    private var previewPixels: Int { FileInfoLayout.previewPixels(width: Double(width)) }

    /// The file whose render the sidebar wants, and at which size.
    private var renderRequest: String? {
        guard case .item(let item) = subject, item.hasThumbnail else { return nil }
        return ThumbnailStore.key(item, vaultID: vaultID, size: previewPixels)
    }

    private func requestRender() {
        guard case .item(let item) = subject, item.hasThumbnail else {
            info.renders.stop(ObjectIdentifier(info))
            return
        }
        info.renders.want([item], vaultID: vaultID, size: previewPixels, owner: ObjectIdentifier(info))
    }

    @ViewBuilder
    private var preview: some View {
        let _ = info.renderArrivals
        Group {
            switch subject {
            case .item(let item):
                if let image = render(for: item) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
                                .strokeBorder(.line)
                        }
                } else {
                    icon(FileIcons.icon(for: item))
                }
            case .folder:
                icon(NSWorkspace.shared.icon(for: .folder))
            case .items:
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(.fgSubtle)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 240)
        .accessibilityHidden(true)
    }

    /// The sidebar's render, else the views' smaller thumbnail while it comes.
    private func render(for item: FileItem) -> NSImage? {
        guard item.hasThumbnail else { return nil }
        return info.renders.image(for: item, vaultID: vaultID, size: previewPixels)
            ?? thumbnails.image(for: item, vaultID: vaultID, size: FileIconSize.thumbnailPixels(for: 200),
                                reusingSize: FileIconSize.thumbnailPixels(for: FileIconSize.standard))
    }

    private func icon(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .frame(width: 96, height: 96)
    }

    // MARK: Header and facts

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.fg)
                .lineLimit(3)
                .truncationMode(.middle)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.fgSubtle)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        switch subject {
        case .item(let item): item.name
        case .folder: folder.isRoot ? vaultName : folder.name
        case .items(let summary): "\(summary.count.formatted()) items"
        }
    }

    private var subtitle: String {
        switch subject {
        case .item(let item): item.kind
        case .folder: "Nothing selected"
        case .items(let summary): Format.bytes(summary.totalBytes)
        }
    }

    private var facts: [FileInfoFact] {
        switch subject {
        case .item(let item):
            return FileInfoFacts.item(item, vault: vaultName, node: nodeName)
        case .items(let summary):
            return FileInfoFacts.selection(summary, folder: folder, vault: vaultName, node: nodeName)
        case .folder:
            guard let folderEntry else { return [] }
            return FileInfoFacts.folder(folderEntry, path: folder, entries: folderEntries, vault: vaultName,
                                        node: nodeName)
        }
    }

    @ViewBuilder
    private func detailsSection(_ item: FileItem, _ kind: FileDetails) -> some View {
        switch info.details(for: item, vaultID: vaultID) {
        case .loaded(let facts):
            if !facts.isEmpty {
                ShareInspectorSection(sectionTitle(item, kind)) {
                    FileInfoFactList(facts: facts)
                }
            }
        case .loading, .pending, nil:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(info.details(for: item, vaultID: vaultID) == .pending
                     ? "The node is reading this file…"
                     : kind == .photo ? "Loading photo details…" : "Loading media details…")
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
            }
        case .notOnServer:
            ShareInspectorSection(sectionTitle(item, kind)) {
                Text(BucketFetch.noDetails)
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .unavailable:
            EmptyView()
        }
    }

    private func sectionTitle(_ item: FileItem, _ kind: FileDetails) -> String {
        switch kind {
        case .photo: "Photo"
        case .media: item.plan?.renderer == WsModel.PreviewPlan.Renderer.audio ? "Audio" : "Video"
        }
    }
}

/// Whether the server's disk has the file, and what each bucket has of it: the server's records, no bucket is asked.
private struct FileWhereaboutsSection: View {
    var item: FileItem
    var vaultID: Int64
    var queries: NodeQueries

    var body: some View {
        let query = queries.query(Ws.Fs.Metadata.self, .init(vaultID: vaultID, path: item.path.rawValue))
        ShareInspectorSection("Where it is") {
            if let places = query.value.flatMap({ FileWhereabouts($0.entry) })?.places {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                    ForEach(places) { place in
                        GridRow {
                            Text(place.name)
                                .foregroundStyle(.fgSubtle)
                                .lineLimit(2)
                                .gridColumnAlignment(.trailing)
                            Text(place.text)
                                .foregroundStyle(place.tone.color)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .font(.callout)
                if item.isLeavingServer { LeavingNote(item: item, vaultID: vaultID, queries: queries) }
            } else if let error = query.error {
                Text(error.message).font(.caption).foregroundStyle(.fgSubtle)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        // The file, or whether it is there, changed.
        .task(id: "\(item.contentSignature)\(item.isInBucketsOnly)\(item.localSetting?.rawValue ?? "")") { await query.refresh() }
        .observing(query)
    }
}

/// Why a file that is to leave the server is still there.
private struct LeavingNote: View {
    var item: FileItem
    var vaultID: Int64
    var queries: NodeQueries

    var body: some View {
        let query = queries.query(Ws.Fs.Keep.Show.self, .init(vaultID: vaultID, path: item.path.rawValue))
        Text(FileWhereabouts.leavingNote(query.value?.view))
            .font(.caption)
            .foregroundStyle(.fgSubtle)
            .fixedSize(horizontal: false, vertical: true)
            .observing(query)
    }
}

extension FileWhereabouts.Tone {
    var color: Color {
        switch self {
        case .good, .plain, .info: .fg
        case .warning: StatusTone.warn.color
        case .bad: StatusTone.danger.color
        }
    }
}

/// Terms and values in two columns, like the other inspectors' definition lists, but without selectable text: the
/// sidebar never takes focus from the browser. Also the Desktop-held vault browser's (``DesktopVaultBrowser``).
struct FileInfoFactList: View {
    var facts: [FileInfoFact]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                GridRow {
                    Text(fact.term)
                        .foregroundStyle(.fgSubtle)
                        .gridColumnAlignment(.trailing)
                    Text(Self.text(fact.value))
                        .foregroundStyle(.fg)
                        .lineLimit(fact.term == "Path" || fact.term == "In" ? 4 : 2)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(Self.help(fact))
                }
            }
        }
        .font(.callout)
    }

    static func text(_ value: FileInfoFact.Value) -> String {
        switch value {
        case .text(let text): text
        case .bytes(let bytes): Format.bytes(bytes)
        case .date(let date): date.formatted(date: .abbreviated, time: .shortened)
        case .wallClock(let date): date.formatted(PhotoFacts.wallClockStyle)
        }
    }

    static func help(_ fact: FileInfoFact) -> String {
        switch fact.value {
        case .bytes(let bytes): "\(bytes.formatted()) bytes"
        case .date(let date): date.formatted(date: .complete, time: .standard)
        case .wallClock(let date):
            date.formatted(Date.FormatStyle(date: .complete, time: .standard, timeZone: .gmt))
                + " (the camera's clock)"
        case .text(let text): text
        }
    }
}

/// The sidebar's leading edge: a hairline that can be dragged to resize it. A drag, not a control: it never takes
/// keyboard focus.
struct FileInfoResizeHandle: View {
    var width: Double
    var onDrag: (Double) -> Void
    var onEnd: (Double) -> Void

    @State private var start: Double?
    @State private var hovering = false

    var body: some View {
        Rectangle()
            .fill(Color.line)
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        guard inside != hovering else { return }
                        hovering = inside
                        if inside { NSCursor.columnResize.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let origin = start ?? width
                                start = origin
                                onDrag(FileInfoLayout.clamped(origin - drag.translation.width))
                            }
                            .onEnded { drag in
                                let origin = start ?? width
                                start = nil
                                onEnd(FileInfoLayout.clamped(origin - drag.translation.width))
                            })
            }
            .onDisappear {
                if hovering { NSCursor.pop() }
                hovering = false
            }
            .accessibilityHidden(true)
    }
}

/// View ▸ Show Info (⌥⌘I) while Files shows.
struct FilesInfoMenu {
    var shown: Bool
    var available: Bool
    var toggle: () -> Void
}

private struct FilesInfoMenuKey: FocusedValueKey {
    typealias Value = FilesInfoMenu
}

extension FocusedValues {
    var filesInfoMenu: FilesInfoMenu? {
        get { self[FilesInfoMenuKey.self] }
        set { self[FilesInfoMenuKey.self] = newValue }
    }
}
