import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VHPreview

/// Thumbnails Desktop makes itself, from a file's plaintext on this Mac, for a Desktop-held vault (no server can read
/// it, so none renders them): JPEGs at the sizes a node keeps (`PreviewContract.thumbnailSizes`, 128, 256 and 512 px on
/// the long side), made only through the system's thumbnail paths, each with a cap, and never as an error.
///
/// - **Images** (everything ImageIO opens, the camera RAW formats macOS decodes among them):
///   `CGImageSourceCreateThumbnailAtIndex` with `kCGImageSourceThumbnailMaxPixelSize` 512, after the source's declared
///   pixel size is checked against ``Limits/maxPixels`` from its properties alone (no pixel decoded). ImageIO then
///   decodes at the reduced size where the format allows it (JPEG's scaled decoding, HEIC's tiles, a RAW's embedded
///   preview or a reduced demosaic), never a full-size image Desktop holds.
/// - **PDFs**: the first page, drawn by Core Graphics into a 512 px bitmap; an encrypted (locked) document, a page
///   larger than ``Limits/maxPDFPageSide`` or a file above ``Limits/maxPDFBytes`` gets none.
/// - **Videos**: a poster from `AVAssetImageGenerator` with `maximumSize` 512 (one frame, at 1 s, or the first for a
///   clip of 2 s or less), the track's orientation applied.
///
/// The smaller sizes are drawn from the 512 px image (no second decode) into a fresh sRGB bitmap: a thumbnail carries no
/// metadata of the original (no location, no camera), and transparency is flattened on white.
///
/// Bounded: files above ``Limits/maxImageBytes`` (images) are skipped before anything is read; one rendering at a time
/// per renderer (its own serial queue, never the main thread or Swift's cooperative pool); and a rendering that takes
/// longer than ``Limits/timeLimit`` is given up (its answer is nil; Core Graphics can't be interrupted, so the queue stays
/// busy until it returns, which also holds back the next one). A decode failure, an unsupported type, a cap or the time
/// limit: nil, never an error.
struct ThumbnailRenderer: Sendable {
    struct Limits: Sendable {
        /// Images (RAW files and large TIFFs included) above this many bytes get no thumbnail.
        var maxImageBytes: Int64 = 512 << 20
        /// PDFs above this many bytes get no thumbnail.
        var maxPDFBytes: Int64 = 256 << 20
        /// An image declaring more pixels than this (width × height) gets none: a decompression bomb's guard.
        var maxPixels = 600_000_000
        /// A PDF page larger than this in points on either side gets none (PDF's own limit is 14,400).
        var maxPDFPageSide: CGFloat = 14_400
        /// How long one rendering may take.
        var timeLimit: Duration = .seconds(15)

        init() {}
    }

    enum Kind: Sendable, Equatable {
        case image, pdf, video
    }

    /// The sizes made, largest last (`PreviewContract.thumbnailSizes`).
    static let sizes = PreviewContract.thumbnailSizes
    static var largest: Int { sizes.max() ?? 512 }

    let limits: Limits
    private let sleep: @Sendable (Duration) async throws -> Void
    private let queue = DispatchQueue(label: "sh.vaulthalla.thumbnails.render", qos: .utility)

    /// `sleep`: how the time limit is waited for (injected by tests).
    init(limits: Limits = Limits(),
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.limits = limits
        self.sleep = sleep
    }

    /// What a file named `name` would get a thumbnail as, by its extension; nil: none.
    static func kind(forName name: String) -> Kind? {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) { return .video }
        return nil
    }

    /// Whether a file of `kind` and `size` bytes is within the caps (checked before the file is copied or read).
    func accepts(_ kind: Kind, size: Int64) -> Bool {
        switch kind {
        case .image: size > 0 && size <= limits.maxImageBytes
        case .pdf: size > 0 && size <= limits.maxPDFBytes
        case .video: size > 0
        }
    }

    /// JPEGs of the file at `url`, by long-side size; nil when it gets none.
    func render(_ url: URL, kind: Kind) async -> [Int: Data]? {
        let limits = limits
        let image: CGImageBox? = switch kind {
        case .image: await withinTimeLimit { Self.image(url, limits: limits).map(CGImageBox.init) }
        case .pdf: await withinTimeLimit { Self.pdfPage(url, limits: limits).map(CGImageBox.init) }
        case .video: await videoPoster(url)
        }
        guard let image else { return nil }
        return Self.jpegs(from: image.image)
    }

    // MARK: the time limit

    /// `work` on the renderer's queue; nil when it hasn't answered within the time limit or the task was cancelled.
    func withinTimeLimit<T: Sendable>(_ work: @escaping @Sendable () -> T?) async -> T? {
        let once = Once<T>()
        let queue = queue
        let sleep = sleep
        let limit = limits.timeLimit
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.arm(continuation)
                let timer = Task {
                    do { try await sleep(limit) } catch { return }
                    once.resume(nil)
                }
                queue.async {
                    once.resume(work())
                    timer.cancel()
                }
            }
        } onCancel: {
            once.resume(nil)
        }
    }

    // MARK: images

    static func image(_ url: URL, limits: Limits) -> CGImage? {
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, noCache), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, noCache) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels <= limits.maxPixels else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: largest,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: PDFs

    static func pdfPage(_ url: URL, limits: Limits) -> CGImage? {
        guard let document = CGPDFDocument(url as CFURL), !document.isEncrypted || document.isUnlocked,
              document.numberOfPages >= 1, let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox).standardized
        guard box.width >= 1, box.height >= 1, box.width <= limits.maxPDFPageSide, box.height <= limits.maxPDFPageSide
        else { return nil }
        let quarterTurns = ((page.rotationAngle % 360) + 360) % 360 / 90
        let pageSize = quarterTurns % 2 == 1 ? CGSize(width: box.height, height: box.width) : box.size
        let scale = CGFloat(largest) / max(pageSize.width, pageSize.height)
        let width = max(1, Int((pageSize.width * scale).rounded()))
        let height = max(1, Int((pageSize.height * scale).rounded()))
        guard let context = bitmap(width: width, height: height) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: pageSize), rotate: 0,
                                                     preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    // MARK: videos

    func videoPoster(_ url: URL) async -> CGImageBox? {
        let once = Once<CGImageBox>()
        let sleep = sleep
        let limit = limits.timeLimit
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.arm(continuation)
                let generation = Task {
                    once.resume(await Self.poster(url))
                }
                Task {
                    do { try await sleep(limit) } catch { return }
                    generation.cancel()
                    once.resume(nil)
                }
            }
        } onCancel: {
            once.resume(nil)
        }
    }

    static func poster(_ url: URL) async -> CGImageBox? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: largest, height: largest)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let at = duration.isNumeric && duration.seconds > 2 ? CMTime(seconds: 1, preferredTimescale: 600) : .zero
        // The async generation ends with the task's cancellation (the time limit cancels it).
        guard !Task.isCancelled, let image = try? await generator.image(at: at).image else { return nil }
        return CGImageBox(image)
    }

    // MARK: JPEGs

    /// The sizes of ``sizes`` from `image` (its long side at most the size; never enlarged), as JPEG.
    static func jpegs(from image: CGImage) -> [Int: Data]? {
        var out: [Int: Data] = [:]
        let long = max(image.width, image.height)
        guard long > 0 else { return nil }
        for size in sizes {
            let scale = min(1, Double(size) / Double(long))
            let width = max(1, Int((Double(image.width) * scale).rounded()))
            let height = max(1, Int((Double(image.height) * scale).rounded()))
            guard let context = bitmap(width: width, height: height) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage(), let jpeg = jpeg(scaled) else { return nil }
            out[size] = jpeg
        }
        return out
    }

    /// An sRGB 8-bit bitmap filled with white.
    static func bitmap(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// A rendered image handed between the renderer's queue and its caller (immutable once made).
struct CGImageBox: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

/// One answer for a continuation that work, a timer and a cancellation race to give: the first one wins.
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var answered = false

    func arm(_ continuation: CheckedContinuation<T?, Never>) {
        let early = lock.withLock { () -> Bool in
            if answered { return true }
            self.continuation = continuation
            return false
        }
        // Cancelled before the continuation existed.
        if early { continuation.resume(returning: nil) }
    }

    func resume(_ value: T?) {
        let waiting = lock.withLock { () -> CheckedContinuation<T?, Never>? in
            guard !answered else { return nil }
            answered = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
