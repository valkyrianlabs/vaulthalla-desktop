import Foundation
import Testing
import VHContract
@testable import VHNodes

/// How Quick Look and the gallery pick a file's preview (#136): RAW photos and videos use the node's render, poster or
/// stream, never a whole-file download; small ordinary files keep today's download.
@Suite struct MediaPreviewTests {
    static func item(_ name: String, size: Int64, mime: String?, plan: WsModel.PreviewPlan?) -> FileItem {
        let entry = WsModel.FsEntry(
            id: 1, name: name, path: "/f/\(name)", absPath: "/mnt/f/\(name)", sizeBytes: size, isHidden: false,
            isSystem: false, createdAt: "2026-01-01T00:00:00Z", updatedAt: "2026-10-01T12:00:00Z",
            metadataVersion: "m1-0", contentVersion: "\"g1-0\"", type: WsModel.FsEntry.TypeValue.file,
            mimeType: mime.map { .value($0) } ?? .null, preview: plan)
        return FileItem(entry: entry, in: VaultPath(normalizing: "/f")) { _, _ in "File" }
    }

    static let gib: Int64 = 1 << 30
    static let videoPlan = WsModel.PreviewPlan(kind: "native_media", renderer: "video", requires: "download",
                                               thumbnail: true, derived: ["poster-jpg", "probe-json",
                                                                          "transcode-h264-720", "transcode-h264-1080"])

    /// Worth: a 9 GB .mov must stream (original when playable, the node's transcode otherwise) and never take the
    /// whole-file download path; an older node without a plan still streams what this Mac plays.
    @Test func videosStreamInsteadOfDownloading() {
        let mov = Self.item("clip.mov", size: 9 * Self.gib, mime: "video/quicktime", plan: Self.videoPlan)
        #expect(mov.isVideo && mov.transcodeKind == "transcode-h264-720")
        #expect(QuickLookRoute.route(for: mov, hasLocalCopy: false, canPlayOriginal: true)
            == .stream(original: true, transcode: "transcode-h264-720"))
        let mkv = Self.item("clip.mkv", size: 9 * Self.gib, mime: "video/x-matroska", plan: Self.videoPlan)
        #expect(QuickLookRoute.route(for: mkv, hasLocalCopy: false, canPlayOriginal: false)
            == .stream(original: false, transcode: "transcode-h264-720"))
        let legacy = Self.item("clip.mp4", size: 9 * Self.gib, mime: nil, plan: nil)
        #expect(QuickLookRoute.route(for: legacy, hasLocalCopy: false, canPlayOriginal: true)
            == .stream(original: true, transcode: nil))
        // Unplayable, no transcode: the poster when the node has one, else nothing (never a 9 GB download).
        let noTranscode = WsModel.PreviewPlan(kind: "native_media", renderer: "video", requires: "download",
                                              thumbnail: true, derived: ["poster-jpg"])
        let avi = Self.item("old.avi", size: 9 * Self.gib, mime: "video/x-msvideo", plan: noTranscode)
        #expect(QuickLookRoute.route(for: avi, hasLocalCopy: false, canPlayOriginal: false) == .render(size: 2048))
        let bare = Self.item("old.avi", size: 9 * Self.gib, mime: "video/x-msvideo", plan: nil)
        guard case .unavailable = QuickLookRoute.route(for: bare, hasLocalCopy: false, canPlayOriginal: false) else {
            Issue.record("a large unplayable video must not download")
            return
        }
    }

    /// Worth: a RAW photo shows the node's render and is never downloaded for macOS to decode; only a copy already
    /// here is handed to Quick Look.
    @Test func rawPhotosUseTheNodesRender() {
        let rendered = WsModel.PreviewPlan(kind: "rendered_image", renderer: "image", requires: "preview", thumbnail: true)
        let rw2 = Self.item("P1000123.RW2", size: 24 << 20, mime: "image/x-panasonic-rw2", plan: rendered)
        #expect(rw2.isCameraRaw)
        #expect(QuickLookRoute.route(for: rw2, hasLocalCopy: false, canPlayOriginal: false) == .render(size: 2048))
        #expect(QuickLookRoute.route(for: rw2, hasLocalCopy: true, canPlayOriginal: false) == .local)
        // An older node without a RAW render: small as it is, it is not downloaded.
        let old = Self.item("P1000123.RW2", size: 24 << 20, mime: "application/octet-stream", plan: nil)
        #expect(old.isCameraRaw)
        guard case .unavailable = QuickLookRoute.route(for: old, hasLocalCopy: false, canPlayOriginal: false) else {
            Issue.record("a RAW without a render must not download")
            return
        }
    }

    /// Worth: small files keep the full-fidelity download (all PDF pages, full-size images); large images use the
    /// render; a large PDF still downloads within the limit; nothing past the limit downloads.
    @Test func ordinaryFilesKeepTheDownloadWhileSmall() {
        let image = WsModel.PreviewPlan(kind: "rendered_image", renderer: "image", requires: "preview", thumbnail: true)
        let pdf = WsModel.PreviewPlan(kind: "rendered_image", renderer: "pdf", requires: "preview", thumbnail: true)
        let route = { (item: FileItem) in QuickLookRoute.route(for: item, hasLocalCopy: false, canPlayOriginal: false) }
        #expect(route(Self.item("a.jpg", size: 3 << 20, mime: "image/jpeg", plan: image)) == .download)
        #expect(route(Self.item("pano.png", size: 300 << 20, mime: "image/png", plan: image)) == .render(size: 2048))
        #expect(route(Self.item("big.pdf", size: 300 << 20, mime: "application/pdf", plan: pdf)) == .download)
        #expect(route(Self.item("notes.txt", size: 1 << 20, mime: "text/plain", plan: nil)) == .download)
        guard case .unavailable = route(Self.item("disk.img", size: 2 * Self.gib, mime: nil, plan: nil)) else {
            Issue.record("past the limit nothing downloads")
            return
        }
    }
}
