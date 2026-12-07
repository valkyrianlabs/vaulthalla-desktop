import AppKit
import SwiftUI

/// Whether the menu bar item is shown (design/mac-experience.md §2 and §3). While it is, the app keeps running with its
/// window closed; while it isn't, closing the window quits, as before the item existed.
enum MenuBarPreferences {
    static let showsItemKey = "menuBar.show"

    static var showsItem: Bool {
        UserDefaults.standard.object(forKey: showsItemKey) as? Bool ?? true
    }
}

/// The app's main window, opened by the Dock, the menu bar panel, or a notification.
enum MainWindow {
    static let id = "main"

    /// SwiftUI's action for opening the window, kept by the menu bar item's label, which lives as long as the item.
    static var open: OpenWindowAction?

    /// A window of the app's own that counts as "the app is open": the main window or Settings, not the item's panel.
    static func isRegular(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled) && window.canBecomeMain && !(window is NSPanel)
    }

    static var window: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(id) == true && isRegular($0) }
    }

    /// Whether the main window is on screen (not closed, not minimized).
    static var isVisible: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized
    }

    /// Brings the main window forward, opening it when it was closed.
    static func show() {
        if let window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let open {
            open(id: id)
        } else {
            window?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
    }

    /// Whether any of the app's own windows is open (on screen or minimized), the item's panel aside.
    static var hasOpenWindow: Bool {
        NSApp.windows.contains { isRegular($0) && ($0.isVisible || $0.isMiniaturized) }
    }

    /// Closes the item's panel (it has no API of its own for that): the key window when it is a panel.
    static func dismissPanel() {
        if let panel = NSApp.keyWindow, !isRegular(panel) { panel.close() }
    }
}

extension Launch {
    /// `Vaulthalla --background`: start without opening a window, as a login launch does.
    static let backgroundFlag = "--background"

    /// Whether this launch should open no window: macOS started the app as a login item (it marks the launch event),
    /// or the flag was passed. Read while the launch event is current (`applicationDidFinishLaunching`).
    static var startedInBackground: Bool {
        if CommandLine.arguments.dropFirst().contains(backgroundFlag) { return true }
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
