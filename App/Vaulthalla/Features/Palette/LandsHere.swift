import AppKit
import SwiftUI

extension View {
    /// Where somebody was led: with a new `id`, the page scrolls to this part and its edge lights up for a moment. nil: nobody was.
    func landsHere(_ id: UUID?) -> some View { modifier(Landing(id: id)) }
}

private struct Landing: ViewModifier {
    var id: UUID?

    @State private var place = Place()
    @State private var isLit = false

    private final class Place { weak var view: NSView? }

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                    .strokeBorder(Color.accentFill, lineWidth: 2)
                    .opacity(isLit ? 0.9 : 0)
                    .allowsHitTesting(false)
            }
            .background { Probe(place: place).accessibilityHidden(true) }
            .task(id: id) {
                guard id != nil else { return }
                // Once the page has come to rest: it may have just opened, and scrolls to its section by itself.
                try? await Task.sleep(for: .milliseconds(620))
                guard !Task.isCancelled else { return }
                place.view?.scrollPageToMiddle()
                withAnimation(Motion.fade(.base)) { isLit = true }
                try? await Task.sleep(for: .seconds(1.4))
                withAnimation(Motion.fade(.long, .exit)) { isLit = false }
            }
    }

    private struct Probe: NSViewRepresentable {
        var place: Place

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            place.view = view
            return view
        }

        func updateNSView(_ view: NSView, context: Context) { place.view = view }
    }
}

extension NSView {
    /// Scrolls the page around this view so that it stands in the middle, or at the top when it is taller than the page.
    fileprivate func scrollPageToMiddle() {
        guard let scroll = enclosingScrollView, let page = scroll.documentView else { return }
        let clip = scroll.contentView, part = page.convert(bounds, from: self)
        let room = clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom
        let top = part.height > room ? part.minY - 16 : part.midY - room / 2
        let most = max(page.frame.height + clip.contentInsets.bottom - clip.bounds.height, -clip.contentInsets.top)
        let y = min(max(top - clip.contentInsets.top, -clip.contentInsets.top), most)
        Motion.animateMove(.slow) { clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y)) }
        scroll.reflectScrolledClipView(clip)
    }
}
