import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Pair another device with the account this Mac acts as on a node (issue #96, pairing.md §3), as the web console's
/// Pair a Device dialog and `vh device pair` do: the node opens its pairing window, requests appear with the
/// requesting device's name, platform, key fingerprint and three codes, and the person picks the code the other device
/// shows. Before anything is approved the sheet states the boundary: the new device acts as that account, with that
/// account's permissions, as a full or a scoped device. The approval is a `device.trust` step-up this Mac's approval
/// key answers (Touch ID, Apple Watch or the password, as the key allows; the sheet says which). A wrong code declines
/// the request (the daemon decides; the real code never reaches this Mac). Closing the sheet closes the window.
///
/// A super admin (the node says `may_pair_for_others`) may choose the account the new device belongs to, their own by
/// default: the window is then opened for that account and the boundary names it, never the approver. While the window
/// is open its requests are also listed in the menu bar panel (``AppModel/openPairings``).
struct PairDeviceSheet: View {
    var node: Node
    /// The account the node says this Mac acts as (the approver).
    var account: DevicePairingApproval.Account?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var pairing: PairAnotherDevice?

    private var approverName: String { account?.name ?? "your account" }

    /// The account the new device will act as: the chosen one, else the approver's.
    private func targetName(_ pairing: PairAnotherDevice?) -> String {
        guard let pairing, let chosen = pairing.forAccount else { return approverName }
        if case .open(let window) = pairing.state, let name = window.ownerName, !name.isEmpty { return name }
        return chosen.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer.and.arrow.down")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.accentText)
                    .frame(width: 38, height: 38)
                    .background(.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pair Another Device")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.fg)
                    Text(pairing?.forAccount == nil
                         ? "\(node.displayName) opens a window for another Mac to ask. Start pairing in Vaulthalla Desktop there; you approve it here by picking the code it shows. It pairs with \(approverName), the account this Mac acts as."
                         : "\(node.displayName) opens a window for another Mac to ask. Start pairing in Vaulthalla Desktop there; you approve it here by picking the code it shows. It pairs into \(targetName(pairing))'s account, not yours.")
                        .font(.callout)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let pairing, pairing.mayPairForOthers, let account {
                AccountChoice(node: node, approver: account, pairing: pairing)
            }

            if let pairing {
                content(pairing)
            } else if model.transport(for: node.id) == nil {
                Callout(tone: .warn, systemImage: "bolt.horizontal.circle") {
                    Text("\(node.displayName) isn't connected.").fontWeight(.medium)
                }
            } else {
                spinner("Opening a pairing window…")
            }

            HStack {
                if let pairing, case .open(let window) = pairing.state {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Label {
                            Text("Pairing stays open for \(Text(Self.clock(window.remaining(at: context.date))).monospacedDigit().foregroundStyle(.fg))")
                        } icon: {
                            Image(systemName: "clock")
                        }
                        .font(.callout)
                        .foregroundStyle(.fgSubtle)
                    }
                }
                Spacer()
                if let pairing {
                    switch pairing.state {
                    case .busy, .failed: Button("Try Again") { pairing.start() }
                    case .closed where !pairing.isPaired: Button("Open Again") { pairing.pairAnother() }
                    case .closed: Button("Pair Another Device") { pairing.pairAnother() }
                    default: EmptyView()
                    }
                }
                Button(pairing?.isPaired == true ? "Done" : "Close") { dismiss() }
                    .keyboardShortcut(pairing?.isPaired == true ? .defaultAction : .cancelAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 640)
        .onAppear(perform: start)
        .onDisappear {
            let pairing = pairing
            if let pairing { model.pairingClosed(pairing, on: node.id) }
            Task { await pairing?.close() }
        }
    }

    private func start() {
        guard pairing == nil, let transport = model.transport(for: node.id) else { return }
        let id = node.id
        let made = PairAnotherDevice(nodeName: node.displayName, transport: transport,
                                     context: ApprovalKeys.context(for: node)) { [weak model] in
            try? model?.approvals?.signer(for: id)
        }
        pairing = made
        model.pairingOpened(made, on: id)
        made.start()
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ pairing: PairAnotherDevice) -> some View {
        switch pairing.state {
        case .opening:
            spinner("Opening a pairing window…")
        case .busy(let words):
            Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                Text("Another pairing window is open").fontWeight(.medium)
                Text("Someone is pairing a device or a server on \(node.displayName), and only one window can be open at a time. Try again when it's done.")
                    .foregroundStyle(.fgMuted)
                Text(words).foregroundStyle(.fgSubtle).textSelection(.enabled)
            }
        case .failed(let words):
            Callout(tone: .danger, systemImage: "xmark.octagon") {
                Text("\(node.displayName) didn't open a pairing window.").fontWeight(.medium)
                Text(words).foregroundStyle(.fgMuted).textSelection(.enabled)
            }
        case .closed:
            if case .paired? = pairing.decision, let decision = pairing.decision {
                Callout(tone: .ok, systemImage: "checkmark.circle") {
                    Text("Paired").fontWeight(.medium)
                    Text(decision.text).foregroundStyle(.fgMuted)
                }
            } else {
                Callout(tone: .unknown, systemImage: "clock") {
                    Text("The pairing window closed").fontWeight(.medium)
                    Text("Requests that weren't approved expired with it. Open it again to keep waiting.")
                        .foregroundStyle(.fgMuted)
                }
            }
        case .open(let window):
            open(window, pairing)
        }
    }

    private func open(_ window: DevicePairingApproval.Window, _ pairing: PairAnotherDevice) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                fact("Server") {
                    Text((window.addresses.isEmpty ? ["\(host):\(window.port)"] : window.addresses).joined(separator: "\n"))
                        .font(.callout.monospaced())
                        .foregroundStyle(.fgMuted)
                        .textSelection(.enabled)
                }
                if let link = window.link {
                    fact("Pairing link") {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(link)
                                .font(.caption.monospaced())
                                .foregroundStyle(.fgSubtle)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Button("Copy") { DeviceFormat.copy(link) }
                                .controlSize(.small)
                                .help("Copy the vaulthalla://pair link: opened on the other Mac, it fills in this server and its key")
                        }
                    }
                }
            }
            .font(.callout)

            VStack(alignment: .leading, spacing: 6) {
                step(1, "On the other Mac, open Vaulthalla Desktop, choose Add Node and enter the server address above (or open the pairing link there), then choose Pair.")
                step(2, "It shows a six-digit code. Check its name and key on the request below, then click the same code. A wrong code declines the request.")
            }
            .font(.callout)
            .foregroundStyle(.fgMuted)

            if !window.remote, !isLoopback {
                Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                    Text("Remote connections are off, so only Vaulthalla Desktop on the server itself can pair. A super admin can turn them on under Devices › All Devices.")
                }
            }
            if let decision = pairing.decision {
                Callout(tone: .warn, systemImage: "info.circle") { Text(decision.text) }
            }
            if let problem = pairing.problem {
                Callout(tone: .danger, systemImage: "xmark.octagon") { Text(problem).textSelection(.enabled) }
            }

            if pairing.requests.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for another device to ask…")
                        .foregroundStyle(.fgSubtle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 22)
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                        .strokeBorder(Color.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            } else {
                ForEach(pairing.requests) { request in
                    requestCard(request, pairing)
                }
                approvalNote
            }
        }
    }

    private func requestCard(_ request: DevicePairingApproval.Request, _ pairing: PairAnotherDevice) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(DeviceFormat.label(request.name))
                        .font(.headline)
                        .foregroundStyle(.fg)
                        .lineLimit(1)
                    Text("\(DeviceFormat.platform(request.platform, appVersion: request.appVersion)) · from \(request.sourceIP)")
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                }
                Spacer()
                Text(request.access.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(request.access == .full ? Color.fgMuted : StatusTone.info.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.surface2, in: Capsule())
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Key").font(.caption).foregroundStyle(.fgSubtle)
                Text(DeviceFormat.grouped(request.fingerprint))
                    .font(.caption.monospaced())
                    .foregroundStyle(.fgMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Callout(tone: pairing.forAccount == nil ? .info : .warn, systemImage: "person.badge.shield.checkmark") {
                Text(request.boundary(account: targetName(pairing), node: node.displayName,
                                      approver: pairing.forAccount == nil ? nil : approverName))
            }
            Text("Which code does \(DeviceFormat.label(request.name)) show?")
                .font(.callout)
                .foregroundStyle(.fgMuted)
            HStack(spacing: 10) {
                ForEach(request.codeChoices, id: \.self) { code in
                    Button {
                        Task { await pairing.approve(request, code: code) }
                    } label: {
                        Text(DeviceFormat.code(code))
                            .font(.system(size: 26, weight: .medium, design: .monospaced))
                            .tracking(1.5)
                            .foregroundStyle(.fg)
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CodeButtonStyle())
                    .help("Approve if \(DeviceFormat.label(request.name)) shows \(DeviceFormat.code(code))")
                    .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
                }
            }
            .disabled(pairing.working != nil)
            HStack {
                if pairing.working == request.id {
                    ProgressView().controlSize(.mini)
                    Text("Waiting for your approval…").font(.caption).foregroundStyle(.fgSubtle)
                }
                Spacer()
                Button("Decline", role: .destructive) { Task { await pairing.deny(request) } }
                    .controlSize(.small)
                    .disabled(pairing.working != nil)
            }
        }
        .padding(16)
        .background(.surface1, in: RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous).strokeBorder(.line, lineWidth: 1)
        }
    }

    /// What clicking a code will ask for: this Mac's approval key's prompt (Touch ID, Apple Watch or the password, or
    /// Touch ID or the password for a key made before Watch approval), or that there's no key here yet.
    @ViewBuilder
    private var approvalNote: some View {
        let approvals = model.approvals
        VStack(alignment: .leading, spacing: 6) {
            if let prompt = approvals?.prompt(for: node.id) {
                Label("Clicking a code asks for \(prompt.asked).", systemImage: prompt.allowsWatch ? "applewatch" : "touchid")
                    .font(.callout)
                    .foregroundStyle(.fgMuted)
                ApprovalKeyWatchOffer(node: node)
            } else {
                Label("This Mac has no approval key on \(node.displayName) yet, so approving here can't work: the node would ask for an approval in its web console.",
                      systemImage: "key")
                    .font(.callout)
                    .foregroundStyle(StatusTone.warn.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ApprovalKeySetupOffer(node: node)
        }
    }

    // MARK: Parts

    private func fact(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label)
                .foregroundStyle(.fgSubtle)
                .frame(width: 90, alignment: .trailing)
            value()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.accentText)
                .frame(width: 18, height: 18)
                .background(.accentSoft, in: Circle())
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func spinner(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.fgSubtle)
        }
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
    }

    private static func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// The address this Mac reaches the node at, when the node advertises none.
    private var host: String {
        node.endpoint.host.contains(":") ? "[\(node.endpoint.host)]" : node.endpoint.host
    }

    private var isLoopback: Bool {
        ["localhost", "127.0.0.1", "::1"].contains(node.endpoint.host.lowercased())
    }
}

/// For a super admin: the account the new device will belong to, their own by default. Choosing another closes the
/// window and opens one for that account (`device.pairing.open {user_id}`); the accounts offered are those that can
/// sign in, as `auth.users.list` says. The node decides.
private struct AccountChoice: View {
    var node: Node
    var approver: DevicePairingApproval.Account
    var pairing: PairAnotherDevice

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.queries(for: node.id) {
            let users = queries.query(Ws.Auth.Users.List.self)
            let accounts = Self.accounts(users.value?.users ?? [], approver: approver)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Picker("Pair into", selection: Binding(
                    get: { pairing.forAccount?.id ?? approver.id },
                    set: { id in
                        let chosen = accounts.first { $0.id == id }
                        Task { await pairing.pair(for: id == approver.id ? nil : chosen) }
                    })) {
                    ForEach(accounts, id: \.id) { account in
                        Text(account.id == approver.id ? "\(account.name) (you)" : account.name).tag(account.id)
                    }
                }
                .fixedSize()
                .disabled(pairing.working != nil || accounts.count < 2)
                Text("As a super admin you can pair a device into another account. It then acts as that account, with that account's permissions, not yours.")
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .observing(users)
        }
    }

    /// The approver first, then every other account that can sign in, by name.
    static func accounts(_ users: [WsModel.UserSummary], approver: DevicePairingApproval.Account)
        -> [DevicePairingApproval.Account]
    {
        let others = users.filter { $0.id != approver.id && $0.isActive && !$0.systemOnly }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { DevicePairingApproval.Account(id: $0.id, name: $0.name, isActive: $0.isActive, systemOnly: $0.systemOnly) }
        return [approver] + others
    }
}

/// The large number-matching buttons: a quiet surface that lights up on hover.
private struct CodeButtonStyle: ButtonStyle {
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.accentSoft : (hovering ? Color.surface3 : Color.surface2),
                        in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous)
                    .strokeBorder(hovering || configuration.isPressed ? Color.accentLine : Color.lineStrong, lineWidth: 1)
            }
            .opacity(isEnabled ? 1 : 0.5)
            .onHover { hovering = $0 }
    }
}
