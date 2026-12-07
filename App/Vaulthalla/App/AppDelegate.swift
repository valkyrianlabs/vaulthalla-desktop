import AppKit
import VHAppLock

/// The app's lifecycle (design/mac-experience.md §3 and §4):
/// - while the menu bar item is shown, closing the window keeps the app running in the Dock;
/// - a launch at login (or with `--background`) opens no window;
/// - quitting, and logging out of macOS, signs out while "Keep me signed in on this Mac" is off (SignIn.swift);
/// - with the app lock on (Settings ▸ Security, IdentityGates.swift), quitting and closing the last window lock the app,
///   and opening it again while it runs asks for the identity check.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The app's model. Set at launch, not by a window: a background launch has none.
    static weak var model: AppModel?
    private var model: AppModel? { Self.model }
    /// Whether this launch opened no window (a login launch, or `--background`).
    private(set) static var launchedInBackground = false
    private var signingOut = false
    private var windowCloseObserver: (any NSObjectProtocol)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Read now, while the launch event is the current Apple event.
        let background = Launch.startedInBackground && MenuBarPreferences.showsItem
        Self.launchedInBackground = background
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { _ in
            // `willClose` arrives while the window is still visible. Check again after it closes.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !MainWindow.hasOpenWindow {
                        Self.model?.lock.lock(.lastWindowClosed)
                    }
                }
            }
        }
        if background {
            for window in NSApp.windows where MainWindow.isRegular(window) { window.close() }
        }
    }

    /// Today's behaviour while the menu bar item is hidden; with it, the app stays to watch the nodes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !MenuBarPreferences.showsItem
    }

    /// Opened again while running (Spotlight, Finder, the Dock) with no window: bring the main window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Opened again with a locked window on screen: that is opening the app, so ask (a reopened window asks itself).
        if flag, let lock = model?.lock, lock.isLocked { Task { await lock.reopened() } }
        guard !flag, MainWindow.open != nil else { return true }
        MainWindow.show()
        return false
    }

    /// The app lock locks on quit, so the MCP bridge (with the pause on) refuses tools while the app isn't running.
    func applicationWillTerminate(_ notification: Notification) {
        model?.lock.lock(.quit)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !SignInPreferences.keepSignedIn, let model, model.isCredentialOwner, model.hasSignedInNodes else {
            return .terminateNow
        }
        if !signingOut {
            signingOut = true
            Task {
                await model.signOut()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}
