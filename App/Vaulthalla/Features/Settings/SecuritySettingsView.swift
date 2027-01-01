import AppKit
import SwiftUI
import VHAppLock
import VHContract
import VHCore

/// Settings ▸ Security: the identity gates on this Mac, all off by default (IdentityGates.swift). Each section says
/// what it protects and what it doesn't; docs/security has the longer version.
struct SecuritySettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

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
                    Text("Ask before showing Recovery Keys, Credentials, Access and the Audit Trail")
                    Text(lock.isEnabled
                         ? "While Vaulthalla is unlocked by the check above, these views don't ask a second time."
                         : "Uses Touch ID or your Mac's password. Locks again when the screen locks or the Mac sleeps.")
                }
            } header: {
                Text("Sensitive views")
            } footer: {
                caption("Protects Recovery Keys, Credentials, Lockboxes, Access and the Audit Trail from a glance or a click. It guards "
                        + "the views only: key backups, sessions and Finder keep working either way.")
            }

            Section {
                if model.nodes.isEmpty {
                    Text("No nodes yet.")
                        .foregroundStyle(.fgSubtle)
                }
                ForEach(model.nodes) { node in
                    NodeGateRow(node: node) { section in
                        model.selectNode(node.id, section: section)
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                }
            } header: {
                Text("On your nodes")
            } footer: {
                caption("Off unless you turn them on. A vault can ask for an identity check before its files open "
                        + "(Vaults, select the vault, Identity check), or a node can ask for every vault (Vaults ▸ "
                        + "Identity Checks). One check opens every protected vault on that node for a while (10 "
                        + "minutes unused by default); Lock Now, or Vaulthalla locking, ends it. With the identity "
                        + "check above on, unlocking Vaulthalla answers every node's check at once. Cancelling never "
                        + "signs you out. Needs the next Vaulthalla release on the node; older nodes show nothing here.")
            }

            Section {
                GateTable()
            } header: {
                Text("What each gate stops")
            } footer: {
                caption("How strong this is depends on what an agent can reach. The node's gates stop every agent "
                        + "however it connects (Vaulthalla's AI bridge, its own pairing, the node's /mcp, vh mcp): "
                        + "the node refuses it and never asks it to verify. They don't stop the S3 gateway or share "
                        + "links on a vault that allows them, an agent holding an S3 key that reaches the vault, or "
                        + "anything running as you that reads files Finder already downloaded to this Mac: Vaulthalla "
                        + "doesn't remove those copies when it locks. The strongest setup protects the vault on the "
                        + "node, allows neither exception, and keeps the vault's files out of Finder on Macs agents run on.")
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
                        + "The barrier for agents is the node's own identity check on a vault or node (above).")
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 260)
    }

    @ViewBuilder private func problem(_ text: String?) -> some View {
        if let text {
            Text(text)
                .font(.bodyText)
                .toned(.warn)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One node's gates: whether it offers identity checks, how many of its vaults ask (or all of them), this Mac's check
/// there, and where each is set.
private struct NodeGateRow: View {
    var node: Node
    var open: (NodeSection) -> Void

    @Environment(AppModel.self) private var model

    var body: some View {
        let queries = model.liveQueries(for: node)
        let supported = queries?.supports(capability: .identityCheck) == .yes
        let vaults = queries.map { $0.query(Ws.Storage.Vault.Accessible.List.self) }
        LabeledContent {
            HStack(spacing: 6) {
                Button("Vaults…") { open(.vaults) }
                    .disabled(queries == nil)
            }
        } label: {
            Text(node.displayName)
            Text(summary(supported: supported, vaults: vaults?.value?.vaults))
        }
        .task(id: supported) {
            if supported, let vaults { await vaults.refreshIfStale() }
        }
    }

    private func summary(supported: Bool, vaults: [WsModel.AccessibleVault]?) -> String {
        guard model.liveQueries(for: node) != nil else { return "Not connected." }
        guard supported else { return "No identity checks: they need the next Vaulthalla release on this node." }
        guard let vaults else { return "Identity checks available." }
        let protected = vaults.filter { $0.identityCheck?.required == true }
        let state = model.identityChecks.lockState(protected.first?.identityCheck, on: node.id)
        let lock = state.isProtected ? " \(state.label)." : ""
        if !vaults.isEmpty, protected.count == vaults.count, protected.contains(where: { $0.identityCheck?.by == "node" }) {
            return "Every vault asks for an identity check (node-wide).\(lock)"
        }
        switch protected.count {
        case 0: return "No vault asks for an identity check."
        case 1: return "1 vault asks for an identity check.\(lock)"
        default: return "\(protected.count) vaults ask for an identity check.\(lock)"
        }
    }
}

/// What each gate stops, honestly: a short table for the Security pane.
private struct GateTable: View {
    private struct Row: Identifiable {
        var gate: String
        var stops: String
        var doesNot: String
        var id: String { gate }
    }

    private let rows: [Row] = [
        Row(gate: "Vault or node identity check (on the node)",
            stops: "Every agent, however it connects; FUSE; the S3 gateway and share links unless the vault allows them; anyone whose check lapsed.",
            doesNot: "Files already downloaded to Finder on a Mac; an exception you allowed."),
        Row(gate: "Vaulthalla's lock (this Mac)",
            stops: "This app's windows and menu bar panel; with the pause switch, the AI bridge on this Mac.",
            doesNot: "Finder, sync, an AI app's own pairing, the node, or other Macs."),
        Row(gate: "Sensitive views (this Mac)",
            stops: "A glance at Recovery Keys, Credentials, Lockboxes, Access and the Audit Trail.",
            doesNot: "Anything else in the app, or any agent."),
    ]

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("Gate").font(.secondaryText.weight(.semibold))
                Text("Stops").font(.secondaryText.weight(.semibold))
                Text("Doesn't stop").font(.secondaryText.weight(.semibold))
            }
            .foregroundStyle(.fgSubtle)
            ForEach(rows) { row in
                Divider().gridCellColumns(3)
                GridRow {
                    Text(row.gate).font(.bodyText.weight(.medium))
                    Text(row.stops).font(.bodyText)
                    Text(row.doesNot).font(.secondaryText).foregroundStyle(.fgSubtle)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#if DEBUG
#Preview("Security") {
    SecuritySettingsView()
        .environment(PreviewSamples.model())
        .frame(width: 520)
}
#endif
