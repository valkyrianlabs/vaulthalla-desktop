import AppKit
import SwiftUI
import VHCore

/// Logs one error when the window's content is laid out bigger than the window's content area, and again only after
/// it fitted in between (issue #156: the Devices page once made the content 2488 pt tall in a 1000 pt window, which
/// showed as a blank window and left nothing in the log). Placed as the background of the window's root view, so its
/// frame is the content's; `ContentOverflowDetector` decides.
///
/// `log show --predicate 'subsystem == "sh.vaulthalla.app" AND category == "navigation"'` lists it with the window's
/// selection trail.
struct ContentOverflowProbe: NSViewRepresentable {
    /// Where the window is (its page), read when an overflow begins.
    var place: () -> String

    func makeNSView(context: Context) -> ContentOverflowProbeView {
        ContentOverflowProbeView(place: place)
    }

    func updateNSView(_ view: ContentOverflowProbeView, context: Context) {
        view.place = place
    }
}

final class ContentOverflowProbeView: NSView {
    var place: () -> String
    private var detector = ContentOverflowDetector()
    /// The window's resizes: the content can stop fitting (or fit again) without changing size itself.
    private var resizes: WindowResizeObservation?

    init(place: @escaping () -> String) {
        self.place = place
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Never in the way of a click.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        measure()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        resizes = window.map { WindowResizeObservation(window: $0) { [weak self] in self?.measure() } }
        measure()
    }

    private func measure() {
        guard let area = window?.contentView?.bounds.size,
              let overflow = detector.measure(content: bounds.size, window: area) else { return }
        let sizes = "content=\(Int(overflow.content.width))x\(Int(overflow.content.height)) "
            + "window=\(Int(overflow.window.width))x\(Int(overflow.window.height))"
        AppModel.navigationLog.error("Window content is larger than the window \(sizes, privacy: .public) \(self.place(), privacy: .public)")
    }
}

/// A window's resize notifications for as long as this lives.
private nonisolated final class WindowResizeObservation {
    private let token: any NSObjectProtocol

    init(window: NSWindow, resized: @escaping @MainActor () -> Void) {
        token = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                                       queue: .main) { _ in
            MainActor.assumeIsolated { resized() }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
