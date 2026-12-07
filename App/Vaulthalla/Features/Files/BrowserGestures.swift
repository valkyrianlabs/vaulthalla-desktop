import AppKit
import VHNodes

// Trackpad gestures the Files views share. Each follows the person's System Settings instead of fixing a gesture:
// macOS sends swipe-between-pages as fluid swipes from scrolling or as three-finger swipe events depending on that
// setting, Look Up (force click or a three-finger tap) as `quickLook(with:)`, spring-loading by hover or force click
// with the person's delay, and secondary clicks as `menu(for:)`. Three-finger drag is plain dragging to an app.

/// The browser's scroll views. Swipe between pages goes back and forward through folders wherever nothing scrolls
/// sideways (or the content is at that edge); a column inside the column view hands sideways scrolls to it.
final class BrowserScrollView: NSScrollView {
    /// Back and forward for swipe between pages; nil where it does nothing.
    var pages: (() -> BrowserActions?)?
    /// False where two-finger sideways scrolls mean something else (the gallery's filmstrip scrolls); three-finger
    /// swipes still go back and forward there.
    var fluidPageSwipes = true
    /// Set on the columns inside the column view: sideways scrolls move the columns, not this one.
    var passesSidewaysScrolls = false
    /// Called after each tile (a resize): the column view lays its columns out again.
    var onTile: (() -> Void)?
    private var passing = false

    override func tile() {
        super.tile()
        onTile?()
    }

    override func scrollWheel(with event: NSEvent) {
        if passesSidewaysScrolls, let outer = enclosingScrollView, routesSideways(event) {
            outer.scrollWheel(with: event)
            return
        }
        if beginPageSwipe(event) { return }
        super.scrollWheel(with: event)
    }

    override func swipe(with event: NSEvent) {
        if !BrowserPages.swipe(event, actions: pages?()) { super.swipe(with: event) }
    }

    /// Decides once per gesture (or per wheel click) whether it is sideways, and keeps that through its momentum.
    private func routesSideways(_ event: NSEvent) -> Bool {
        if event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            passing = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        }
        let routed = passing
        if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { passing = false }
        return routed
    }

    /// A two-finger sideways scroll with "Swipe between pages" set to scrolling: tracked as a fluid swipe when there
    /// is a folder to go back or forward to and nothing left to scroll that way.
    private func beginPageSwipe(_ event: NSEvent) -> Bool {
        guard let pages, fluidPageSwipes, event.phase == .began, NSEvent.isSwipeTrackingFromScrollEventsEnabled,
              abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY), let actions = pages() else { return false }
        guard atEdge(towardsStart: event.scrollingDeltaX > 0) else { return false }
        let back = actions.canGo(false)
        let forward = actions.canGo(true)
        guard back || forward else { return false }
        var finished = false
        event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount],
                              dampenAmountThresholdMin: forward ? -1 : 0, max: back ? 1 : 0) { amount, _, isComplete, _ in
            // The amount settles on 1 (back), -1 (forward) or 0 (let go before the threshold).
            guard isComplete, !finished, amount != 0 else { return }
            finished = true
            actions.go(amount < 0)
        }
        return true
    }

    private func atEdge(towardsStart: Bool) -> Bool {
        guard let document = documentView else { return true }
        let visible = contentView.bounds
        return towardsStart ? visible.minX <= document.frame.minX + 0.5 : visible.maxX >= document.frame.maxX - 0.5
    }
}

/// Swipe between pages set to three fingers: macOS sends swipe events instead of scrolls.
enum BrowserPages {
    /// Goes back (a swipe to the right) or forward; false when the event isn't a sideways swipe this handles.
    static func swipe(_ event: NSEvent, actions: BrowserActions?) -> Bool {
        guard let actions, event.deltaX != 0 else { return false }
        let forward = event.deltaX < 0
        if actions.canGo(forward) { actions.go(forward) }
        return true
    }
}

/// Look Up on a file, the way Finder answers it: Quick Look for that file. A force click on a name renames instead
/// (``BrowserRenameGesture``); folders have no preview. Either way the item takes the gesture, so macOS doesn't fall
/// back to a dictionary lookup of the name.
enum BrowserForceClick {
    /// True when an item took the gesture; otherwise the view passes the event on (`super`).
    static func quickLook(_ item: FileItem?, onName: Bool, actions: BrowserActions?) -> Bool {
        guard let item else { return false }
        if !item.isDirectory, !onName { actions?.open(item) }
        return true
    }

    /// Whether Look Up came from a force click (which renames on a name) rather than a three-finger tap (which the
    /// person chose for Look Up, and which previews from the name too).
    static func isForceClick(_ event: NSEvent) -> Bool {
        event.type != .quickLook
    }
}

/// Spring-loaded folders: a folder under a drag opens after the person's spring-loading delay, or at once with a force
/// click. A folder never springs open under itself.
enum BrowserSpringLoading {
    static func options(over folder: VaultPath?, _ info: any NSDraggingInfo, vaultID: Int64) -> NSSpringLoadingOptions {
        guard let folder else { return .disabled }
        if let paths = BrowserDrop.entries(info.draggingPasteboard, vaultID: vaultID),
           paths.contains(where: { $0.contains(folder) }) {
            return .disabled
        }
        if BrowserDrop.entries(info.draggingPasteboard, vaultID: vaultID) == nil,
           BrowserDrop.fileURLs(info.draggingPasteboard).isEmpty {
            return .disabled
        }
        return .enabled
    }
}

/// Haptic feedback where Finder gives it: a snap when a size or zoom reaches a detent.
enum BrowserHaptics {
    static func snap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

/// Keys after a view switch or a new folder: the view that just appeared takes them, unless something else in the
/// window (the search field, a sheet's field) already holds them.
enum BrowserFocus {
    static func claim(_ view: NSView) {
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window else { return }
            let responder = window.firstResponder
            if responder == nil || responder === window || (responder as? NSView)?.window !== window {
                window.makeFirstResponder(view)
            }
        }
    }
}

/// Keeps a drag's source view and its coordinator alive until the drag ends: a folder springing open replaces the
/// view the drag started in, and AppKit still calls it when the drag finishes.
enum BrowserDragKeeper {
    private static var kept: [ObjectIdentifier: [AnyObject]] = [:]

    static func keep(_ objects: [AnyObject], for session: NSDraggingSession) {
        kept[ObjectIdentifier(session)] = objects
    }

    static func release(_ session: NSDraggingSession) {
        kept[ObjectIdentifier(session)] = nil
    }
}
