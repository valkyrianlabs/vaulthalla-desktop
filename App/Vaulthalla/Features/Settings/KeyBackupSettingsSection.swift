import SwiftUI
import VHNodes

/// Settings → 1Password: one line saying what this Mac backs up vault keys for across its paired nodes (desktop#48).
/// Each node's Overview shows the grant itself and can stop it.
struct KeyBackupSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let paired = model.nodes.filter { $0.pairing.isPaired }
        let stores = paired.map { model.liveQueries(for: $0) }
        let entries = zip(paired, stores).map { node, queries in
            KeyBackupGrantCopy.Entry(node: node.displayName, status: queries?.keyBackupGrantStatus ?? .unknown)
        }
        Section {
            LabeledContent {
                EmptyView()
            } label: {
                Text("Key backup from this Mac")
                Text(KeyBackupGrantCopy.summary(entries))
            }
        } footer: {
            Text("Each node’s Overview shows which vaults, where the grant came from and when it was last used, and can stop it.")
                .foregroundStyle(.secondary)
        }
        // Keeps every connected node's grant fresh while Settings shows the line.
        .task(id: zip(paired, stores).map { "\($0.id.rawValue):\($1 != nil)" }) {
            let observers = stores.compactMap { $0 }.map { queries in
                Task { await queries.keyBackupGrants().observe() }
            }
            await withTaskCancellationHandler {
                for observer in observers { await observer.value }
            } onCancel: {
                for observer in observers { observer.cancel() }
            }
        }
    }
}
