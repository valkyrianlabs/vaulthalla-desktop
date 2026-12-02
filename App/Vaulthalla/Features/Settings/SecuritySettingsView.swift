import SwiftUI
import VHAppLock

/// Settings ▸ Security: the identity gates on this Mac, all off by default (IdentityGates.swift). Each section says
/// what it protects and what it doesn't; docs/security has the longer version.
struct SecuritySettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let lock = model.lock
        Form {
            Section {
                Toggle(isOn: Binding(get: { lock.isEnabled }, set: { on in Task { await lock.setEnabled(on) } })) {
                    Text("Require an identity check when Vaulthalla opens")
                    Text("Asks for Touch ID, your Apple Watch or your Mac's password before any window or the menu bar panel shows. Turning it on or off asks once too.")
                }
                Picker(selection: Binding(get: { lock.idlePeriod }, set: { lock.setIdlePeriod($0) })) {
                    ForEach(AppLockIdlePeriod.allCases) { period in
                        Text(period.title).tag(period)
                    }
                } label: {
                    Text("Lock when idle for")
                    Text("With no keyboard or pointer use in Vaulthalla. It also locks when you quit, close its last window, lock the screen, put the Mac to sleep or switch users.")
                }
                .disabled(!lock.isEnabled)
                LabeledContent {
                    Button("Lock Now") { lock.lock(.command) }
                        .disabled(!lock.canLock)
                } label: {
                    Text("Lock Vaulthalla")
                    Text("Also in the Vaulthalla menu, ⌃⌘L.")
                }
                problem(lock.settingsProblem)
            } header: {
                Text("When Vaulthalla opens")
            } footer: {
                caption("Protects this app's windows and menu bar panel from someone at your unlocked Mac. It doesn't "
                        + "stop Finder: files already on this Mac stay readable to anything running as you, and sync "
                        + "keeps going while it's locked.")
            }

            Section {
                Toggle(isOn: Binding(get: { lock.sensitiveViewsRequired },
                                     set: { on in Task { await lock.setSensitiveViewsRequired(on) } })) {
                    Text("Ask before showing Recovery Keys, Credentials and Access")
                    Text(lock.isEnabled
                         ? "While Vaulthalla is unlocked by the check above, these views don't ask a second time."
                         : "Uses Touch ID or your Mac's password. Locks again when the screen locks or the Mac sleeps.")
                }
            } header: {
                Text("Sensitive views")
            } footer: {
                caption("Protects Recovery Keys, Credentials, Lockboxes and Access from a glance or a click. It guards "
                        + "the views only: key backups, sessions and Finder keep working either way.")
            }

            Section {
                Toggle(isOn: Binding(get: { lock.pausesAgents }, set: { lock.setPausesAgents($0) })) {
                    Text("Pause AI apps while Vaulthalla is locked")
                    Text(lock.isEnabled
                         ? "Claude, Claude Code and Codex get \"Vaulthalla Desktop is locked\" for every tool until you unlock."
                         : "Needs the identity check above: without it Vaulthalla is never locked.")
                }
                .disabled(!lock.isEnabled && !lock.pausesAgents)
            } header: {
                Text("AI apps")
            } footer: {
                caption("Pauses the bridge Vaulthalla gives AI apps on this Mac. It doesn't stop an AI app's own "
                        + "pairing, which is a device on your nodes (revoke it under Devices), or the node itself. "
                        + "The barrier for agents is the node's own identity check on a vault or node, which requires "
                        + "the next Vaulthalla release on the node.")
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 260)
    }

    @ViewBuilder private func problem(_ text: String?) -> some View {
        if let text {
            Text(text)
                .font(.callout)
                .foregroundStyle(StatusTone.warn.color)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

#if DEBUG
#Preview("Security") {
    SecuritySettingsView()
        .environment(PreviewSamples.model())
        .frame(width: 520)
}
#endif
