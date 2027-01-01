import ImageIO
import SwiftUI
import VHFlow

/// A page header over a living picture, edge to edge. The picture is the host's (`backdrop`); the words stand at the lower
/// left, where it stays dark.
struct ArtHeader<Content: View, Backdrop: View>: View {
    var height: CGFloat
    @ViewBuilder var content: Content
    @ViewBuilder var backdrop: Backdrop

    var body: some View {
        content
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, 18)
            .padding(.top, 20)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .bottomLeading)
            .background {
                backdrop
                    // Into the page, so the picture has no lower edge.
                    .overlay(alignment: .bottom) {
                        LinearGradient(colors: [.canvas.opacity(0), .canvas], startPoint: .top, endPoint: .bottom).frame(height: 44)
                    }
                    .allowsHitTesting(false)
            }
            .clipped()
    }
}

/// How far a page has scrolled under its picture. Only the picture reads it, so scrolling lays nothing else out again.
@Observable
final class ArtScroll {
    /// 0 at rest, 1 when the header has left.
    fileprivate(set) var collapse = 0.0
}

/// The picture itself.
struct ArtBackdrop: View {
    enum Plate: String {
        case midnightGate = "MidnightGate"
        case theCrossing = "TheCrossing"

        var plate: HeaderArt.Plate { self == .midnightGate ? .midnightGate : .theCrossing }
    }

    /// A node's state, for pages that don't import the map's module.
    typealias State = FlowNode.State

    var plate: Plate
    var tint = HeaderArt.Tint.cyan
    var state = State.healthy
    var bytesPerSecond = 0.0
    var scroll: ArtScroll?

    @SwiftUI.State private var image: CGImage?

    var body: some View {
        ZStack {
            Color.canvas
            if let image {
                let collapse = scroll?.collapse ?? 0
                HeaderArtView(HeaderArt(plate: plate.plate, tint: tint, state: state, bytesPerSecond: bytesPerSecond,
                                        words: CGRect(x: 0, y: 0, width: 0.55, height: 1)),
                              image: image, collapse: collapse, isHeld: collapse >= 1)
                    .transition(.opacity)
            }
        }
        .task {
            guard image == nil else { return }
            image = await ArtPlates.image(plate.rawValue)
        }
    }
}

extension View {
    /// Tells `scroll` how far this scroll view has gone, in steps the picture can show.
    @ViewBuilder
    func follows(_ scroll: ArtScroll?, height: CGFloat) -> some View {
        if let scroll {
            onScrollGeometryChange(for: Double.self) { geometry in
                let gone = Double((geometry.contentOffset.y + geometry.contentInsets.top) / height)
                return (min(max(gone, 0), 1) * 40).rounded() / 40
            } action: { _, now in
                scroll.collapse = now
            }
        } else {
            self
        }
    }
}

/// The plates, decoded once and away from the main thread.
private enum ArtPlates {
    private static var loading: [String: Task<CGImage?, Never>] = [:]

    static func image(_ name: String) async -> CGImage? {
        if let known = loading[name] { return await known.value }
        let url = Bundle.main.url(forResource: name, withExtension: "heic")
        let task = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        loading[name] = task
        return await task.value
    }
}
