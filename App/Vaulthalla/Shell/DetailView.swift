import OSLog
import SwiftUI
import VHCore

/// Routes the selection to one view per section.
struct DetailView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let node = model.selectedNode, model.nodePage != .allNodes {
                nodePage(node)
                    .modifier(Arriving(node.id, model.navigation.arrival))
                    .readsRole(on: node)
                    .navigationSubtitle(node.displayName)
                    .offersSetupGuide(for: node)
                    .id(node.id)
            } else if model.allNodesPage == .home {
                HomeView()
                    .navigationTitle("Home")
                    .navigationSubtitle("")
            } else if model.allNodesPage == .thisMacVaults, let desktop = model.thisMacVaults {
                ThisMacVaultsView(cloud: model.cloud, desktop: desktop, aiApps: model.thisMacAIApps)
                    .navigationTitle("Vaults")
                    .navigationSubtitle("This Mac")
            } else if model.allNodesPage == .cloud, model.cloud != nil {
                CloudView(section: model.cloudSection)
                    .navigationTitle(model.cloudSection.title)
                    .navigationSubtitle("Vaulthalla Cloud")
            } else if model.allNodesPage == .recoveryKeys {
                SensitiveGate(title: "Recovery Keys") { AllRecoveryKeysView() }
                    .navigationTitle("Recovery Keys")
                    .navigationSubtitle("All Nodes")
            } else {
                AllNodesView()
                    .navigationTitle("All Nodes")
                    .navigationSubtitle("")
            }
        }
        // A page's own minimum height never becomes the window's (issue #156).
        .fillsDetailColumn()
        .vaulthallaCanvas()
        .onChange(of: model.restorableSelection, initial: true) { _, selection in
            model.logSelection(selection)
        }
        // With the sidebar's pair: whether the window's views were torn down when it went blank (issue #156).
        .onAppear { AppModel.navigationLog.notice("Detail appeared") }
        .onDisappear { AppModel.navigationLog.notice("Detail disappeared") }
        .onChange(of: model.nodePage, initial: true) { _, page in
            if case .unavailable(let section) = page {
                AppModel.navigationLog.notice("Selected section unavailable section=\(section.rawValue, privacy: .public)")
            }
        }
    }

    @ViewBuilder
    private func nodePage(_ node: Node) -> some View {
        switch model.nodePage {
        case .allNodes:
            AllNodesView().navigationTitle("All Nodes")
        case .section(let section):
            sectionView(section, node: node).navigationTitle(section.title)
        case .unavailable(.audit):
            // It knows why: the role, the server's version or the connection.
            sectionView(.audit, node: node).navigationTitle(NodeSection.audit.title)
        case .unavailable(let section):
            NodePage(node: node, section: section) {
                Panel {
                    EmptyState(
                        "\(section.title) is unavailable",
                        systemImage: "exclamationmark.triangle",
                        message: "This page opens when the node supports it and reports it is available."
                    ) {
                        Button("Retry Connection") { model.testConnection(for: node.id) }
                            .disabled(!model.canTestConnection(for: node.id))
                        Button("Back to All Nodes") { model.showAllNodes() }
                    }
                }
            }
            .navigationTitle(section.title)
        }
    }

    @ViewBuilder
    private func sectionView(_ section: NodeSection, node: Node) -> some View {
        switch section {
        case .overview: NodeOverviewView(node: node)
        case .files: FilesView(node: node)
        case .vaults: VaultsView(node: node)
        case .mirroredVaults: MirroredVaultsView(node: node)
        case .credentials: SensitiveGate(title: "Credentials") { CredentialsView(node: node) }
        case .shares: SharesView(node: node)
        case .lockboxes: SensitiveGate(title: "Lockboxes") { LockboxesView(node: node) }
        case .access: SensitiveGate(title: "Access") { AccessView(node: node) }
        case .sync: SyncView(node: node)
        case .syncConflicts: SyncConflictsView(node: node)
        case .cost: CostView(node: node)
        case .s3Gateway: S3GatewayView(node: node)
        case .email: SensitiveGate(title: "Email") { EmailView(node: node) }
        case .recoveryKeys: SensitiveGate(title: "Recovery Keys") { RecoveryKeysView(node: node) }
        case .devices: DevicesView(node: node)
        case .audit: SensitiveGate(title: "Audit Trail") { AuditView(node: node) }
        }
    }
}

/// A server's page that was just opened comes the last few points from the side its server stands on in the list (M9). What was there
/// before is gone at once, and the page brings its own placeholders: nothing waits for this.
private struct Arriving: ViewModifier {
    private let way: CGFloat
    private let duration: Motion.Duration
    @State private var isThere: Bool

    init(_ server: NodeID, _ arrival: ServerNavigation.Arrival?) {
        let arrival = arrival.flatMap { $0.server == server && $0.isUnderWay() && !Motion.isStill ? $0 : nil }
        way = CGFloat(arrival?.side ?? 0) * 14
        duration = arrival?.isSwitch == true ? .base : .slow
        _isThere = State(initialValue: arrival == nil)
    }

    func body(content: Content) -> some View {
        content
            .offset(y: isThere ? 0 : way)
            .animation(Motion.travel(duration), value: isThere)
            .onAppear { isThere = true }
    }
}
