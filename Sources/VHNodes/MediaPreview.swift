public import Foundation
import UniformTypeIdentifiers

/// What kind of media a file is, for previews: from the node's plan first, then its MIME type and name.
public extension FileItem {
    /// A video (`video/*`, the plan's `video` renderer, or a movie by its extension).
    var isVideo: Bool {
        guard !isDirectory else { return false }
        if plan?.renderer == "video" { return true }
        if let mime = mimeType?.lowercased(), mime.hasPrefix("video/") { return true }
        return Self.type(of: name)?.conforms(to: .movie) == true
    }

    /// A camera RAW photo (.RW2, .CR3, .NEF, .ARW, .DNG …). macOS decodes many of them, but only a copy already on
    /// this Mac is decoded here: a RAW is never downloaded just to preview it.
    var isCameraRaw: Bool {
        guard !isDirectory else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        if Self.rawExtensions.contains(ext) { return true }
        if let mime = mimeType?.lowercased(), mime.hasPrefix("image/x-"),
           mime.contains("raw") || Self.rawExtensions.contains(where: { mime.hasSuffix("-\($0)") }) {
            return true
        }
        return Self.type(of: name)?.conforms(to: .rawImage) == true
    }

    /// The node's H.264 transcode for playback, when its plan lists one (the first listed is its preferred size).
    var transcodeKind: String? {
        guard let derived = plan?.derived else { return nil }
        if let kind = derived.first(where: { $0.hasPrefix("transcode-") }) { return kind }
        return derived.contains("transcode") ? "transcode-h264-720" : nil
    }

    private static let rawExtensions: Set<String> = [
        "rw2", "raw", "rwl", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "dng", "raf", "orf", "pef",
        "ptx", "srw", "3fr", "fff", "iiq", "mos", "x3f", "erf", "kdc", "dcr", "mrw", "mef", "gpr",
    ]

    private static func type(of name: String) -> UTType? {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)
    }
}

/// How Quick Look (Space) and the gallery show one file, decided once per selection. The node's own preview comes
/// first for RAW photos and videos: a multi-gigabyte original is never downloaded just to look at it.
public enum QuickLookRoute: Hashable, Sendable {
    /// A copy is already on this Mac: hand it to Quick Look (which also decodes camera RAW).
    case local
    /// Play it in place, streaming over HTTP ranges: the original when this Mac can play it, else the node's transcode.
    case stream(original: Bool, transcode: String?)
    /// The node's large render (a RAW preview, a video poster, a big image), `size` px on its long side.
    case render(size: Int)
    /// Download the whole original into the private preview folder (small files: today's path).
    case download
    /// Nothing to show: the reason, shown with the file's icon.
    case unavailable(String)

    public struct Policy: Sendable, Hashable {
        /// Files up to this size keep the download path when nothing better fits (full PDFs, full-resolution images).
        public var smallFile: Int64 = 64 << 20
        /// Nothing larger is ever downloaded for a preview.
        public var downloadLimit: Int64 = 1 << 30
        /// The node's largest render (`/preview?size=`, clamped there to 2048).
        public var renderSize = 2048

        public init() {}
    }

    /// `hasLocalCopy`: an original of this version is already on this Mac. `canPlayOriginal`: AVFoundation plays the
    /// file's type (the app asks it; a refusal at playback still falls back to the transcode).
    public static func route(for item: FileItem, hasLocalCopy: Bool, canPlayOriginal: Bool,
                             policy: Policy = Policy()) -> QuickLookRoute
    {
        if item.isDirectory { return .unavailable("Folders open in the browser.") }
        if hasLocalCopy { return .local }
        let size = item.size ?? 0
        if item.isVideo {
            let transcode = item.transcodeKind
            if canPlayOriginal || transcode != nil { return .stream(original: canPlayOriginal, transcode: transcode) }
            if item.hasThumbnail { return .render(size: policy.renderSize) }
            if size <= policy.smallFile { return .download }
            return .unavailable("This node can't make a playable version of this video. Download it to play it.")
        }
        if item.isCameraRaw {
            if item.hasThumbnail { return .render(size: policy.renderSize) }
            return .unavailable("This node can't make a preview of this RAW photo. Download it to open it on this Mac.")
        }
        if size <= policy.smallFile { return .download }
        // Large images: the node's render. A PDF keeps its pages: downloaded while it is within the limit.
        if item.hasThumbnail, item.plan?.renderer != "pdf" { return .render(size: policy.renderSize) }
        if size <= policy.downloadLimit { return .download }
        return .unavailable("Too large to preview here. Download it instead.")
    }
}
