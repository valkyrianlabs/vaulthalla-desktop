import AppKit
import SwiftUI
import VHNodes

/// Settings' panes, in tab order.
enum SettingsPane: String, Hashable {
    case general, security, notifications, agents, onePassword, finder, about
}

struct SettingsView: View {
    @State private var pane = SettingsView.initialPane
    @Environment(AppModel.self) private var model

    private static var initialPane: SettingsPane {
        #if DEBUG
        // `-VHDebugSettings security` (DebugSnapshot): open on that pane.
        if let name = UserDefaults.standard.string(forKey: "VHDebugSettings"), let pane = SettingsPane(rawValue: name) {
            return pane
        }
        #endif
        return .general
    }

    var body: some View {
        // With the app lock on, Settings is a window like any other: the lock screen until the check passes.
        AppLockGate(minHeight: 260) {
            TabView(selection: $pane) {
                Tab("General", systemImage: "gearshape", value: .general) {
                    GeneralSettingsView()
                }
                Tab("Security", systemImage: "lock.shield", value: .security) {
                    SecuritySettingsView()
                }
                Tab("Notifications", systemImage: "bell.badge", value: .notifications) {
                    NotificationsSettingsView()
                }
                Tab("Agents", systemImage: "sparkles", value: .agents) {
                    AgentsSettingsView()
                }
                Tab("1Password", systemImage: "key.horizontal", value: .onePassword) {
                    OnePasswordSettingsView()
                }
                Tab("Finder", systemImage: "folder.badge.gearshape", value: .finder) {
                    FinderSettingsView()
                }
                Tab("About", systemImage: "info.circle", value: .about) {
                    AboutView()
                }
            }
        }
        .frame(width: 520)
        .onChange(of: model.palette.settingsPane, initial: true) { _, asked in
            guard let asked else { return }
            (pane, model.palette.settingsPane) = (asked, nil)
        }
        // The panel colour, not the system's grey, behind every pane's own groups.
        .scrollContentBackground(.hidden)
        .background { Color.canvasRaised.ignoresSafeArea() }
        .containerBackground(Color.canvasRaised, for: .window)
        .preferredColorScheme(.dark)
        .tint(.accentFill)
    }
}

struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Nodes") {
                LabeledContent("Saved nodes") {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.registryURL])
                    }
                }
                LabeledContent("Count", value: model.nodes.count.formatted())
            }
            MenuBarSettingsSection()
            SignInSettingsSection()
            UpdateSettingsSection()
            Section("Connections") {
                Text("Each node is reached over the best address that proves its server key: this Mac, the local "
                     + "network, a VPN, then the internet. A node's Overview shows the route in use and why a better "
                     + "one wasn't.")
                    .foregroundStyle(.fgSubtle)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 220)
    }
}

/// The menu bar item and "Open at login" (design/mac-experience.md §2 to §4).
private struct MenuBarSettingsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(MenuBarPreferences.showsItemKey) private var showsItem = true

    var body: some View {
        let login = model.loginItem
        Section("Menu Bar") {
            Toggle(isOn: $showsItem) {
                Text("Show Vaulthalla in the menu bar")
                Text(showsItem
                     ? "Vaulthalla keeps running when its window is closed and watches your nodes from the menu bar."
                     : "Closing the window quits Vaulthalla. Nothing watches your nodes while it isn't open.")
            }
            Toggle(isOn: Binding(get: { login.isEnabled }, set: { login.setEnabled($0) })) {
                Text("Open at login")
                Text(loginCaption(login.status))
            }
            .disabled(!showsItem || login.status == .unavailable)
            if login.status == .requiresApproval {
                LabeledContent("Turned off in System Settings") {
                    Button("Open Login Items…") { MainAppLoginItem.openSystemSettings() }
                }
            }
            if let problem = login.problem {
                Text(problem)
                    .font(.bodyText)
                    .toned(.warn)
            }
        }
        .onChange(of: scenePhase) { _, _ in login.refresh() }
        .onAppear { login.refresh() }
    }

    private func loginCaption(_ status: LoginItemStatus) -> String {
        if !showsItem { return "Turn on the menu bar item to let Vaulthalla start in the background at login." }
        switch status {
        case .enabled: return "Starts in the Dock and menu bar with its window closed. Listed under Login Items in System Settings."
        case .disabled: return "Vaulthalla starts when you open it."
        case .requiresApproval: return "macOS is holding it back until you allow it under Login Items."
        case .unavailable: return "This build can't be a login item."
        }
    }
}

/// "Keep me signed in on this Mac" and Sign Out (SignIn.swift). The identity gates are Settings ▸ Security.
private struct SignInSettingsSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage(SignInPreferences.keepSignedInKey) private var keepSignedIn = true
    @State private var confirmingSignOut = false
    @State private var signingOut = false
    @State private var outcome: String?

    var body: some View {
        Section("Sign-In") {
            Toggle(isOn: $keepSignedIn) {
                Text("Keep me signed in on this Mac")
                Text(keepSignedIn
                     ? "Paired nodes stay signed in across quits, restarts and macOS logins."
                     : "Quitting Vaulthalla or logging out of macOS signs this Mac out of every node and removes its vaults from Finder.")
            }
            LabeledContent {
                Button(signingOut ? "Signing Out…" : "Sign Out…", role: .destructive) { confirmingSignOut = true }
                    .disabled(signingOut || !model.isCredentialOwner || !model.hasSignedInNodes)
            } label: {
                Text("Sign out of every node")
                Text("Revokes this Mac on each node and deletes its keys here. Pair again to sign back in.")
            }
        }
        .confirmationDialog("Sign this Mac out of every node?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each node revokes this Mac, its keys are deleted here, and Vaulthalla's vaults leave Finder with the copies downloaded to this Mac, including changes not uploaded yet. The nodes stay listed; pair again to use one.")
        }
        .alert("Signed out", isPresented: Binding(get: { outcome != nil }, set: { if !$0 { outcome = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(outcome ?? "")
        }

    }

    private func signOut() async {
        signingOut = true
        defer { signingOut = false }
        guard let report = await model.signOut() else { return }
        var lines: [String] = []
        let unreached = report.notRevoked.keys.compactMap { model.node(withID: $0)?.displayName }.sorted()
        if !unreached.isEmpty {
            lines.append("This Mac's keys are deleted, but \(unreached.formatted(.list(type: .and))) couldn't be told. "
                         + "Revoke this Mac there under Devices in the web console.")
        }
        if let problem = report.domainProblem {
            lines.append("Finder's vaults couldn't all be removed: \(problem)")
        }
        outcome = lines.isEmpty ? "Every node revoked this Mac." : lines.joined(separator: "\n\n")
    }
}

private struct AboutView: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(short) (\(build))"
    }

    private var copyright: String? {
        Bundle.main.infoDictionary?["NSHumanReadableCopyright"] as? String
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
            Wordmark(size: 22)
            Text(version)
                .font(.secondaryText)
                .monospacedDigit()
                .foregroundStyle(.fgSubtle)
                .textSelection(.enabled)
            Text("The native cockpit for your Vaulthalla nodes.")
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
                .padding(.top, 4)
            if let copyright {
                Text(copyright)
                    .font(.secondaryText)
                    .foregroundStyle(.fgFaint)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(32)
    }
}

#if DEBUG
#Preview("Settings") {
    SettingsView()
        .environment(PreviewSamples.model())
}
#endif
