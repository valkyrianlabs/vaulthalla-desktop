import AppKit
import Foundation
import LocalAuthentication
import os
import SwiftUI
import VHAppLock
import VHCore

/// The identity gates on this Mac (Settings ▸ Security), as the app uses them: VHAppLock's state machine with an
/// `LAContext` as the proof a passed check hands to `onUnlock`.
typealias IdentityLock = AppLock<LAContext>

/// The platform half of the identity gates (VHAppLock holds the state machine): the identity check through
/// LocalAuthentication, the Mac's own events (screen lock, sleep, user switch), the keyboard and pointer events that
/// keep the app from going idle, and `app-lock.json` beside the registry for the MCP bridge (``AppLockShare``).
///
/// Everything is off by default: no lock, sensitive views shown without asking, AI apps never paused. With the app
/// lock on, windows and the menu bar panel show a lock screen until a check passes. It gates views and, with the pause
/// switch, the AI-app bridge. Sessions, sync, key backups, the File Provider extension and the background agent never
/// ask and never wait for it.
///
/// The seam for node identity checks: `lock.onUnlock` receives the evaluated `LAContext` (so Secure Enclave approval
/// keys can sign with that one authentication, through `kSecUseAuthenticationContext`), and `lock.onLock` is called
/// whenever the unlocked app locks.
final class IdentityGates {
    let lock: IdentityLock
    /// Whether AI apps are paused now, for this Mac's own AI-app tools (any thread).
    let agentPause: AgentPauseFlag

    private let authenticator: LocalAuthenticator
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    private var eventMonitor: Any?

    /// `shareURL`: where the MCP bridge reads the lock (`app-lock.json` beside the registry); nil writes nothing
    /// (previews). `authenticate` stands in for LocalAuthentication (DEBUG snapshots); nil: the real check.
    init(defaults: UserDefaults = .standard, shareURL: URL?, authenticate: IdentityLock.Authenticate? = nil) {
        let authenticator = LocalAuthenticator()
        self.authenticator = authenticator
        lock = IdentityLock(defaults: defaults,
                            authenticate: authenticate ?? { [authenticator] reason in await authenticator.authenticate(reason) })
        lock.cancelAuthentication = { [authenticator] in authenticator.cancel() }
        let agentPause = AgentPauseFlag()
        self.agentPause = agentPause
        lock.onAgentPauseChange = { pause in
            // The app's own AI-app tools (this Mac's vaults) read it in process; the bridge reads the file.
            agentPause.set(pause == .paused)
            if let shareURL { Self.publish(pause, to: shareURL) }
        }
        lock.activate()

        let on: (AppLockTrigger) -> @Sendable (Notification) -> Void = { [weak lock] trigger in
            { [weak lock] _ in MainActor.assumeIsolated { lock?.lock(trigger) } }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observers = [
            (distributed, distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main,
                                                  using: on(.screenLocked))),
            (workspace, workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main,
                                              using: on(.sleep))),
            (workspace, workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil,
                                              queue: .main, using: on(.userSwitched))),
        ]
        // Keyboard and pointer events in the app's own windows (a local monitor sees nothing sent to other apps).
        // Recording one is a clock read; nothing is observed or redrawn for it.
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                       .mouseMoved, .leftMouseDragged, .rightMouseDragged]
        ) { [weak lock] event in
            lock?.noteActivity()
            return event
        }
    }

    isolated deinit {
        for (center, observer) in observers { center.removeObserver(observer) }
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }

    /// Writes what the bridge should do: the file while the pause is armed, nothing while it is off.
    private static func publish(_ pause: AppLockAgentPause, to url: URL) {
        do {
            switch pause {
            case .off: try AppLockShare.remove(at: url)
            case .paused: try AppLockShare(agentsPaused: true).save(to: url)
            case .running: try AppLockShare(agentsPaused: false).save(to: url)
            }
        } catch {
            Logger(subsystem: "sh.vaulthalla.app", category: "app-lock").error(
                "couldn't tell the MCP bridge about the lock: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// One identity check at a time with LocalAuthentication: Touch ID, an Apple Watch or the Mac's password
/// (`.deviceOwnerAuthentication`). The context of a check that passed is the proof handed on.
final class LocalAuthenticator {
    private var current: LAContext?

    func authenticate(_ reason: String) async -> AppLockAuthOutcome<LAContext> {
        let context = LAContext()
        current = context
        defer { if current === context { current = nil } }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                return .cancelled
            }
            return .passed(context)
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return .cancelled
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Takes the prompt that is up down (the app locked meanwhile).
    func cancel() {
        current?.invalidate()
        current = nil
    }
}

/// Shows `content` unless the app lock is locked, else the lock screen. A window coming forward while the app is
/// locked asks once (``AppLock/windowOpened()``), so opening the app asks without a click; a window that stays open
/// through an idle or screen lock waits for Unlock.
struct AppLockGate<Content: View>: View {
    var minWidth: CGFloat? = nil
    var minHeight: CGFloat? = nil
    @ViewBuilder var content: Content

    @Environment(AppModel.self) private var model
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let lock = model.lock
        Group {
            if lock.isLocked {
                AppLockScreen(lock: lock)
                    .frame(minWidth: minWidth, minHeight: minHeight)
                    #if DEBUG
                    .onAppear { DebugSnapshot.runForLockScreen(model: model) }
                    #endif
            } else {
                content
            }
        }
        // Active, not merely created: a login launch makes the window and closes it before it ever comes forward.
        .onChange(of: appearsActive, initial: true) { _, active in
            if active, lock.isLocked { Task { await lock.windowOpened() } }
        }
        // Which of the two the window shows, for the navigation trail (issue #156).
        .onChange(of: lock.isLocked, initial: true) { _, locked in
            AppModel.navigationLog.notice("Window shows \(locked ? "the lock screen" : "the app", privacy: .public)")
        }
    }
}

/// What a locked window shows: why, and Unlock….
struct AppLockScreen: View {
    let lock: IdentityLock

    var body: some View {
        EmptyState("Vaulthalla is locked", systemImage: "lock.fill", message: message) {
            Button {
                Task { await lock.unlock() }
            } label: {
                if lock.state == .unlocking {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Unlock…", systemImage: "touchid")
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(lock.state == .unlocking)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.canvas)
        .containerBackground(Color.canvas, for: .window)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .preferredColorScheme(.dark)
        .tint(.accentFill)
    }

    private var message: String {
        if let problem = lock.problem { return problem }
        return "Unlock with Touch ID, your Apple Watch or your Mac's password. Finder and sync keep working while it's locked."
    }
}

/// Shows `content` only while the sensitive views are open, else a locked placeholder with an Unlock button.
struct SensitiveGate<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    @Environment(AppModel.self) private var model

    var body: some View {
        let lock = model.lock
        if lock.sensitiveViewsOpen {
            content
        } else {
            EmptyState("\(title) is locked", systemImage: "lock",
                       message: lock.sensitiveProblem ?? "Unlock with Touch ID or your Mac's password to show it. Vaulthalla asks because Settings ▸ Security says so.") {
                Button("Unlock", systemImage: "touchid") { Task { await lock.unlockSensitiveViews() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .frame(maxHeight: .infinity)
        }
    }
}
