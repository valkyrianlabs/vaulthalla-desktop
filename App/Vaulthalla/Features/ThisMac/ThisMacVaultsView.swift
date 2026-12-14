import SwiftUI

/// This Mac ▸ Vaults: the vaults this Mac holds itself (Desktop-held vaults), the local space of design/lite-node.md,
/// apart from the paired servers. Shown only with ``DesktopVaultsFeature`` on (off by default). The panels are the ones
/// the Vaulthalla Cloud ▸ Storage pane showed, unchanged; creating a vault still needs the cloud link, as before.
struct ThisMacVaultsView: View {
    var cloud: CloudModel
    var desktop: DesktopVaultsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.stackSpacing + 8) {
                SectionHeader(eyebrow: "This Mac", title: "Vaults", subtitle: "Vaults this Mac holds: their keys are made and kept here.") {
                    if cloud.phase == .linked {
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await cloud.refresh() } }
                            .controlSize(.small)
                            .disabled(cloud.busy)
                    }
                }
                if let message = cloud.message {
                    Callout(tone: cloud.messageIsError ? .warn : .info,
                            systemImage: cloud.messageIsError ? "exclamationmark.triangle" : "info.circle") {
                        Text(message)
                    }
                }
                // Vaults whose storage is in the person's own account need no link: they come first.
                if !desktop.leftVaults.isEmpty { LeftVaultsPanel(desktop: desktop) }
                CloudMacVaultsPanel(cloud: cloud)
            }
            .padding(Theme.pagePadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .task {
            await desktop.startLeft()
            if cloud.phase == .linked, cloud.lastRefresh.map({ Date.now.timeIntervalSince($0) > 30 }) ?? true {
                await cloud.refresh()
            }
        }
    }
}
