import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VHCore
import VHFinder

/// The same File Provider selection from a vault's row, its inspector, or its Files browser.
struct VaultFinderControl: View {
    var node: Node
    var vaultID: Int64
    var name: String
    var canAdd: Bool
    var includesDrag = false

    @Environment(AppModel.self) private var model
    @State private var adding = false

    private var finder: FinderVaults { model.finderVaults }

    var body: some View {
        if let domain = VaultDomain(node: node, vaultID: vaultID, vaultName: name) {
            control(domain)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private func control(_ domain: VaultDomain) -> some View {
        let snapshot = finder.snapshot(for: domain.id)
        if snapshot?.state == .active {
            HStack(spacing: 6) {
                Button("In Finder", systemImage: "folder") { Task { await finder.open(domain.id) } }
                    .help("Open \(name) in Finder under Locations")
                    .accessibilityLabel("Open \(name) in Finder")
                if includesDrag, let snapshot {
                    VaultFavoritesDrag(domain: domain, snapshot: snapshot, finder: finder)
                }
            }
            .buttonStyle(.borderless)
            .contextMenu {
                Button("Make Alias…") { Task { await finder.makeAlias(domain.id, name: name) } }
            }
        } else if let snapshot, finder.isStuck(snapshot) {
            Button("Add Again", systemImage: "arrow.clockwise") { Task { await finder.addAgain(snapshot) } }
                .help("Add \(name) again after allowing Vaulthalla in File Providers")
        } else if snapshot?.state == .needsUserApproval || finder.isPending(domain.id) && finder.awaitingApproval {
            Button("Allow in System Settings…", systemImage: "gearshape") { FinderVaults.openApprovalSettings() }
                .help("Turn on Vaulthalla in File Providers, then return here.")
        } else if let snapshot {
            Button("Finder: \(snapshot.state.label)", systemImage: "arrow.clockwise") { Task { await finder.refresh() } }
                .help("Check this vault's Finder status again.")
        } else if finder.problem != nil {
            Button("Retry Finder", systemImage: "arrow.clockwise") { Task { await finder.refresh() } }
                .help(finder.problem ?? "")
        } else {
            Button(adding || finder.isPending(domain.id) ? "Adding to Finder…" : "Show in Finder",
                   systemImage: "folder.badge.plus") {
                guard model.sessions != nil, canAdd, !adding else { return }
                adding = true
                Task {
                    await finder.show(domain)
                    adding = false
                }
            }
            .buttonStyle(.borderless)
            .disabled(!finder.loaded || !canAdd || adding || finder.isPending(domain.id))
            .help(canAdd ? "Show \(name) under Locations in Finder" : "This vault must be active and available to your account.")
        }
    }
}

/// Finder Favorites accepts the registered folder itself. Offer a link so dragging outside the sidebar does not
/// move the File Provider folder or make a copy of its contents.
private struct VaultFavoritesDrag: View {
    var domain: VaultDomain
    var snapshot: DomainSnapshot
    var finder: FinderVaults
    @State private var folder: URL?

    var body: some View {
        Group {
            if let folder {
                FolderLinkDrag(url: folder, name: domain.displayName)
                    .frame(width: 20, height: 20)
            } else {
                Image(systemName: "link")
                    .foregroundStyle(.fgFaint)
                    .frame(width: 20, height: 20)
                    .help("Open the vault in Finder and drag its folder into Favorites.")
            }
        }
        .task(id: snapshot) {
            folder = nil
            let resolved = await finder.folderURL(domain.id)
            guard !Task.isCancelled else { return }
            folder = resolved
        }
    }
}

private struct FolderLinkDrag: NSViewRepresentable {
    var url: URL
    var name: String

    func makeNSView(context: Context) -> LinkView {
        let view = LinkView()
        view.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        view.imageScaling = .scaleProportionallyDown
        view.setAccessibilityElement(true)
        return view
    }

    func updateNSView(_ view: LinkView, context: Context) {
        view.url = url
        view.toolTip = "Drag \(name) into Favorites in Finder"
        view.setAccessibilityLabel(view.toolTip)
    }

    final class LinkView: NSImageView, NSDraggingSource {
        var url: URL?
        private var dragging = false
        private var scopedURL: URL?

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {}

        override func mouseDragged(with event: NSEvent) {
            guard let url, !dragging else { return }
            dragging = true
            if url.startAccessingSecurityScopedResource() { scopedURL = url }
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: NSWorkspace.shared.icon(for: UTType.folder))
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
            -> NSDragOperation
        {
            context == .outsideApplication ? .link : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = nil
            dragging = false
        }
    }
}
