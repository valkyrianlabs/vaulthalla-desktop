import AppKit
import ServiceManagement
import SwiftUI
import VHContract
import VHCore
import VHFinder
import VHNodes
import VHReplica

/// Settings ▸ Finder: every vault of every paired node, each with a Show in Finder switch (one File Provider domain per
/// vault, design/architecture.md §7). Finder shows what the paired account may see, as the server decides; files download
/// when opened. This also walks the operator through the consent gate in System Settings.
struct FinderSettingsView: View {
    @Environment(AppModel.self) private var model

    private var finder: FinderVaults { model.finderVaults }

    private var pairedNodes: [Node] {
        model.nodes.filter { if case .paired = $0.pairing { true } else { false } }
    }

    /// Domains no paired node accounts for: a node removed from this Mac, or an identifier Desktop didn't make.
    private var otherDomains: [DomainSnapshot] {
        let nodes = Set(pairedNodes.map(\.id))
        return finder.domains.filter { domain in domain.vault.map { !nodes.contains($0.nodeID) } ?? true }
    }

    var body: some View {
        Form {
            Section {
                Text("Vaults you show here appear in Finder under Locations, like iCloud Drive. Files download when you "
                    + "open them, and macOS removes downloaded copies when it needs the space. Finder shows exactly what "
                    + "your Vaulthalla account can see.")
                    .foregroundStyle(.fgMuted)
            }

            if finder.awaitingApproval {
                Section {
                    Callout(tone: .warn, systemImage: "hand.raised") {
                        Text("Turn on Vaulthalla in System Settings")
                            .fontWeight(.semibold)
                            .foregroundStyle(.fg)
                        Text("macOS shows no vault in Finder until you allow Vaulthalla under General ▸ Login Items & "
                            + "Extensions ▸ File Providers. Your other vaults are added once it's on.")
                            .foregroundStyle(.fgMuted)
                    }
                    Button("Open File Providers Settings", systemImage: "gearshape") {
                        FinderVaults.openApprovalSettings()
                    }
                }
            }

            if finder.agentState != .notNeeded {
                Section {
                    BackgroundAgentStatus(state: finder.agentState)
                }
            }

            if !finder.removals.isEmpty {
                Section {
                    ForEach(finder.removals.reversed()) { removal in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(removal.displayName)
                                .foregroundStyle(.fg)
                            Text(removal.reason)
                                .font(.secondaryText)
                                .foregroundStyle(.fgSubtle)
                            Text(removal.at, format: .dateTime)
                                .font(.secondaryText)
                                .foregroundStyle(.fgFaint)
                        }
                    }
                    Button("Dismiss") { finder.dismissRemovals() }
                } header: {
                    Text("Removed from Finder")
                }
            }

            if pairedNodes.isEmpty {
                Section {
                    Text("Pair a node to show its vaults in Finder.")
                        .foregroundStyle(.fgSubtle)
                }
            }
            ForEach(pairedNodes) { node in
                NodeVaultsSection(node: node, queries: model.liveQueries(for: node), finder: finder)
            }

            if !otherDomains.isEmpty {
                Section("Other vaults in Finder") {
                    ForEach(otherDomains) { domain in
                        HStack {
                            Text(domain.displayName)
                                .foregroundStyle(.fg)
                            Spacer()
                            Button("Remove") { Task { await finder.remove(identifier: domain.identifier) } }
                        }
                    }
                }
            }

            if let problem = finder.problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(StatusTone.warn.color)
                }
            }

            #if DEBUG
            FinderDeveloperSection(finder: finder)
            #endif
        }
        .formStyle(.grouped)
        .frame(minHeight: 460)
        // The system reports no change in a domain's approval, so read it again while the tab is open.
        .task {
            while !Task.isCancelled {
                await finder.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        // Remove from Finder: checks for changes that haven't uploaded and keeps them aside.
        .finderRemovalFlow()
    }
}

/// The background agent that keeps Finder fresh while Desktop is closed, as macOS and its last check-in report it
/// (``AgentRegistration/state(hasDomains:status:failure:heartbeat:now:)``).
private struct BackgroundAgentStatus: View {
    var state: AgentState

    var body: some View {
        switch state {
        case .notNeeded:
            EmptyView()
        case .running(let lastCheck):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Finder stays up to date while Vaulthalla is closed")
                        .foregroundStyle(.fg)
                    Text("Background item running, last checked \(lastCheck, format: .relative(presentation: .named)).")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
            } icon: {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(StatusTone.ok.color)
            }
        case .notRunning(let lastCheck):
            callout(tone: .info, systemImage: "clock", title: "Background item on, not running yet",
                    detail: (lastCheck.map { "It last checked in \($0.formatted(.relative(presentation: .named))). " }
                             ?? "It hasn't checked in yet. ")
                        + "macOS starts it within a minute of turning it on. If this stays, check that Vaulthalla is "
                        + "on under General ▸ Login Items & Extensions.")
        case .needsApproval:
            callout(tone: .info, systemImage: "arrow.clockwise", title: "Keep Finder up to date while Vaulthalla is closed",
                    detail: "Vaulthalla's background item is off under General ▸ Login Items & Extensions. Turn it on "
                        + "so Finder picks up changes and removes vaults this Mac may no longer open.")
        case .notRegistered:
            callout(tone: .warn, systemImage: "exclamationmark.triangle", title: "Background item not registered",
                    detail: "Finder isn't kept up to date while Vaulthalla is closed. Vaulthalla registers its "
                        + "background item while a vault is in Finder and tries again in a moment.")
        case .failed(let error):
            callout(tone: .warn, systemImage: "exclamationmark.triangle", title: "Couldn't turn on the background item",
                    detail: "Finder isn't kept up to date while Vaulthalla is closed. macOS said: \(error)")
        }
    }

    @ViewBuilder
    private func callout(tone: StatusTone, systemImage: String, title: String, detail: String) -> some View {
        Callout(tone: tone, systemImage: systemImage) {
            Text(title)
                .fontWeight(.semibold)
                .foregroundStyle(.fg)
            Text(detail)
                .foregroundStyle(.fgMuted)
        }
        Button("Open Login Items Settings", systemImage: "gearshape") {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

/// One node's vaults: what its accessible list offers, plus domains of the node the list no longer has.
private struct NodeVaultsSection: View {
    var node: Node
    var queries: NodeQueries?
    var finder: FinderVaults

    private var nodeDomains: [DomainSnapshot] {
        finder.domains.filter { $0.vault?.nodeID == node.id }
    }

    var body: some View {
        Section(node.displayName) {
            if let queries {
                VaultList(node: node, vaults: VaultChoices(queries: queries), domains: nodeDomains, finder: finder)
            } else {
                Text("\(node.displayName) isn't connected. Vaults already in Finder keep working when it's back.")
                    .foregroundStyle(.fgSubtle)
                ForEach(nodeDomains) { domain in
                    if let id = domain.vault {
                        FinderVaultRow(name: domain.displayName, id: id, domain: nil, canShow: false, finder: finder)
                    }
                }
            }
        }
    }
}

private struct VaultList: View {
    var node: Node
    var vaults: VaultChoices
    var domains: [DomainSnapshot]
    var finder: FinderVaults

    var body: some View {
        Group {
            switch vaults.state {
            case .idle, .loading:
                Text("Loading vaults…")
                    .foregroundStyle(.fgSubtle)
            case .failed(let error):
                Text(Self.words(QueryProblem(error)))
                    .foregroundStyle(.fgSubtle)
            case .loaded(let choices, _):
                if choices.isEmpty {
                    Text("Your account reaches no vault here.")
                        .foregroundStyle(.fgSubtle)
                }
                ForEach(choices) { choice in
                    if let domain = VaultDomain(node: node, vaultID: choice.id, vaultName: choice.name) {
                        FinderVaultRow(name: choice.name, id: domain.id, domain: domain, canShow: choice.canOpen,
                                       finder: finder, unavailable: unavailable(choice))
                    }
                }
                // In Finder, but the list no longer has it: the vault was deleted or the account lost access.
                ForEach(domains.filter { domain in !choices.contains { $0.id == domain.vault?.vaultID } }) { domain in
                    if let id = domain.vault {
                        FinderVaultRow(name: domain.displayName, id: id, domain: nil, canShow: false, finder: finder,
                                       unavailable: "No longer listed for your account")
                    }
                }
            }
        }
        .task(id: vaults.observation) { await vaults.observe() }
    }

    private static func words(_ problem: QueryProblem) -> String {
        switch problem {
        case .denied: "Your account can't list vaults here."
        case .notFound(let message), .failed(let message): message
        case .offline: "Reconnecting…"
        case .noAnswerYet: "Waiting for the node to answer…"
        case .mismatch: CompatibilityWords.shortMismatch(legacy: false)
        }
    }

    private func unavailable(_ choice: VaultChoice) -> String? {
        if !choice.isActive { return "This vault is inactive" }
        if choice.access != .browse { return "Your account can't browse this vault" }
        return nil
    }
}

private struct FinderVaultRow: View {
    var name: String
    var id: VaultDomainID
    /// What to add when switched on; nil for a row that can only be removed.
    var domain: VaultDomain?
    var canShow: Bool
    var finder: FinderVaults
    var unavailable: String?

    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.finderRemoval) private var requestRemoval

    private var snapshot: DomainSnapshot? { finder.snapshot(for: id) }

    /// The system's own state, read again every few seconds while this tab is open.
    private var linkStatus: FinderLinkStatus { finder.status(for: id) }

    private var isActive: Bool { linkStatus == .linked }

    /// The vault in Desktop's file browser, in the main window.
    private func openInVaulthalla() {
        guard let node = model.node(withID: id.nodeID) else { return }
        model.selectNode(node.id, section: .files)
        FilesWorkspaces.workspace(for: node, model: model).open(vault: id.vaultID, name: name)
        openWindow(id: "main")
        NSApp.activate()
    }

    private var shown: Binding<Bool> {
        Binding {
            finder.isShown(id)
        } set: { on in
            if on {
                if let domain { Task { await finder.show(domain) } }
            } else if finder.snapshot(for: id) != nil {
                requestRemoval(id, name)
            } else {
                Task { await finder.hide(id) }
            }
        }
    }

    private var status: (label: String, tone: StatusTone)? {
        switch linkStatus {
        case .notLinked: unavailable.map { ($0, .unknown) }
        case .checking: nil
        case .linked: (linkStatus.title, .ok)
        case .adding, .queued: (linkStatus.title, .info)
        case .hidden: (linkStatus.title, .unknown)
        case .unreadable, .needsApproval, .stuck, .turnedOff, .removedOutside, .disconnected: (linkStatus.title, .warn)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .foregroundStyle(.fg)
                if let status {
                    Text(status.label)
                        .font(.secondaryText)
                        .foregroundStyle(status.tone == .ok ? StatusTone.ok.color : .fgSubtle)
                }
            }
            Spacer()
            if linkStatus.primaryAction == .addAgain, let snapshot {
                Button("Add Again") { Task { await finder.addAgain(snapshot) } }
                    .help("Remove this vault from Finder and add it again, so it comes up allowed")
            }
            if isActive {
                Button("Open", systemImage: "folder") { Task { await finder.open(id) } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Open in Finder")
            }
            Toggle("Show in Finder", isOn: shown)
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!finder.isShown(id) && (!canShow || domain == nil))
        }
        // Drag the vault into Finder for an alias to its folder.
        .onDrag { isActive ? finder.aliasProvider(id, name: name) : NSItemProvider() }
        .contextMenu {
            if isActive {
                Button("Open in Finder") { Task { await finder.open(id) } }
                Button("Make Alias…") { Task { await finder.makeAlias(id, name: name) } }
            }
            if canShow || snapshot != nil {
                Button("Open in Vaulthalla", action: openInVaulthalla)
            }
        }
    }
}

#if DEBUG
/// Developer details: where the registry lives and the raw domains, as the system reports them.
private struct FinderDeveloperSection: View {
    @Environment(AppModel.self) private var model
    var finder: FinderVaults

    var body: some View {
        Section {
            LabeledContent("Node list") {
                Text(model.registryURL.path(percentEncoded: false))
                    .font(.secondaryCode)
                    .foregroundStyle(.fgMuted)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
            }
            if let registry = model.registry {
                LabeledContent("Location", value: registry.location.source.label)
                LabeledContent("At launch", value: registry.migration.description)
            }
            ForEach(finder.domains) { domain in
                LabeledContent(domain.displayName) {
                    Text("\(domain.identifier) · \(domain.state.label)")
                        .font(.secondaryCode)
                        .foregroundStyle(.fgSubtle)
                        .textSelection(.enabled)
                }
            }
            if !finder.pending.isEmpty {
                LabeledContent("Pending", value: finder.pending.map(\.id.identifier).joined(separator: ", "))
            }
        } header: {
            Text("Developer")
        }
    }
}

extension RegistryLocation.Source {
    var label: String {
        switch self {
        case .appGroup: "App Group container"
        case .applicationSupport: "Application Support"
        case .forwarded: "App Group container (via the migration marker)"
        }
    }
}
#endif
