import AppKit
import SwiftUI

/// A title that travels from where it was clicked to its place in the inspector. The inspector is a split view item of
/// its own, which SwiftUI's matched geometry doesn't reach across, so a copy of the title flies above the window while
/// both ends stay where they are. The far end moves while the inspector slides in: the copy is placed frame by frame
/// towards wherever it is. Under Reduce Motion nothing flies.
@MainActor
final class TitleTravel: NSObject {
    /// Where a title stands: its view, asked for its place when it is needed.
    final class Anchor: Equatable {
        weak var view: NSView?
        nonisolated static func == (lhs: Anchor, rhs: Anchor) -> Bool { lhs === rhs }

        /// In the window, from the bottom left; nil while it isn't on screen.
        fileprivate var place: (window: NSWindow, frame: NSRect)? {
            guard let view, let window = view.window, view.bounds.width > 0 else { return nil }
            return (window, view.convert(view.bounds, to: nil))
        }
    }

    private var copy: NSView?
    private var link: CADisplayLink?
    private var from = NSRect.zero
    private var to: Anchor?
    private var began: CFTimeInterval?
    private var landed: () -> Void = {}

    /// Flies `title` from `origin` to `target`, which stays hidden until `landed`.
    func fly(_ title: String, from origin: NSRect, to target: Anchor, landed: @escaping () -> Void) {
        land()
        guard !Motion.isReduced, let place = target.place, let content = place.window.contentView,
              let frame = content.superview, origin.width > 0 else { return landed() }
        let picture = ImageRenderer(content: Text(title).font(.groupTitle).foregroundStyle(Color.fg)
            .frame(width: place.frame.width, alignment: .topLeading)
            .environment(\.colorScheme, .dark))
        picture.scale = place.window.backingScaleFactor
        guard let image = picture.nsImage else { return landed() }
        let view = PassThrough(image: image)
        view.imageScaling = .scaleNone
        view.imageAlignment = .alignTopLeft
        view.wantsLayer = true
        view.setAccessibilityHidden(true)
        // Beside the content, not in it: SwiftUI's own view doesn't draw a view it didn't put there.
        frame.addSubview(view, positioned: .above, relativeTo: content)
        copy = view
        from = origin
        to = target
        began = nil
        self.landed = landed
        step(to: 0)
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let start = began ?? link.targetTimestamp
        began = start
        let elapsed = link.targetTimestamp - start
        if elapsed >= Motion.Duration.slow.rawValue || !step(to: Motion.progress(after: elapsed, of: .slow)) { land() }
    }

    @discardableResult
    private func step(to progress: Double) -> Bool {
        guard let copy, let content = copy.superview, let end = to?.place?.frame else { return false }
        // The top left corners meet: the two titles may wrap differently.
        let x = from.minX + (end.minX - from.minX) * progress
        let top = from.maxY + (end.maxY - from.maxY) * progress
        copy.frame = content.convert(NSRect(x: x, y: top - end.height, width: end.width, height: end.height), from: nil)
        return true
    }

    private func land() {
        link?.invalidate()
        link = nil
        copy?.removeFromSuperview()
        copy = nil
        let done = landed
        landed = {}
        done()
    }

    private final class PassThrough: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension View {
    /// Marks this view as one end of a title's travel.
    func travelAnchor(_ anchor: TitleTravel.Anchor) -> some View { background { AnchorView(anchor: anchor) } }
}

private struct AnchorView: NSViewRepresentable {
    var anchor: TitleTravel.Anchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}

extension TitleTravel.Anchor {
    /// Where it stands now, in its window.
    var frame: NSRect? { place?.frame }
}
