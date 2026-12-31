import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// This Mac's key-backup grant on the node (desktop#48, server #362): the vaults it backs up to 1Password without
/// asking, where the grant came from, when it was last used and its state, in plain words with what brings it back.
/// One action, Stop Backup, revokes it (no approval: the node needs none). The panel asks for no approval: a backup run
/// makes, extends or resumes the grant itself, with one approval on this Mac when new vaults need covering
/// (`KeyBackupSync`).
struct KeyBackupPanel: View {
    var node: Node
    var queries: NodeQueries

    @State private var confirming: KeyBackupGrant?
    @State private var revoking = false
    @State private var revokeError: WsError?
    @State private var outcome: String?

    var body: some View {
        let grants = queries.keyBackupGrants()
        let vaults = queries.query(Ws.Storage.Vault.List.self)
        let status = queries.keyBackupGrantStatus
        Panel(title: KeyBackupGrantCopy.title, subtitle: KeyBackupGrantCopy.subtitle) {
            VStack(alignment: .leading, spacing: 12) {
                content(status, grants: grants, names: names(vaults.value))
                if let outcome {
                    Label(outcome, systemImage: "checkmark.circle")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
                MutationError(error: revokeError)
            }
        } actions: {
            if case .grant(let grant) = status, grant.isLive {
                Button(revoking ? "Stopping…" : KeyBackupGrantCopy.revokeButton, role: .destructive) {
                    outcome = nil
                    revokeError = nil
                    confirming = grant
                }
                .controlSize(.small)
                .disabled(revoking)
            }
        }
        .environment(queries)
        .observing(grants, polling: .seconds(60))
        .observing(vaults)
        .confirmationDialog(KeyBackupGrantCopy.revokeTitle(node: node.displayName), isPresented: presented,
                            titleVisibility: .visible, presenting: confirming) { grant in
            Button(KeyBackupGrantCopy.revokeConfirm, role: .destructive) {
                Task { await revoke(grant) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { grant in
            Text(KeyBackupGrantCopy.revokeMessage(node: node.displayName, vaults: grant.vaultIDs.count))
        }
    }

    @ViewBuilder
    private func content(_ status: KeyBackupGrantStatus, grants: NodeQuery<Ws.Device.Backup.Grant.List>,
                         names: [Int64: String]) -> some View {
        switch status {
        case .grant(let grant):
            GrantDetails(grant: grant, node: node, names: names)
        case .none:
            prose(KeyBackupGrantCopy.noGrant(node: node.displayName))
        case .unsupported:
            prose(KeyBackupGrantCopy.unsupported(node: node.displayName))
        case .unknown:
            if let error = grants.error {
                InlineProblem(error: error, subject: "this Mac's key backup")
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Asking \(node.displayName)…")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
            }
        }
    }

    private func prose(_ text: String) -> some View {
        Text(text)
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Vault names by id, from the node's vault list (a vault it didn't list reads as its id).
    private func names(_ list: Ws.Storage.Vault.List.Response?) -> [Int64: String] {
        Dictionary((list?.vaults ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    private var presented: Binding<Bool> {
        Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })
    }

    private func revoke(_ grant: KeyBackupGrant) async {
        revoking = true
        defer { revoking = false }
        switch await queries.revokeKeyBackupGrant(grant.id) {
        case .success: outcome = KeyBackupGrantCopy.revoked(node: node.displayName)
        case .failure(let error): revokeError = error
        }
    }
}

/// The grant itself: its state badge and what it means, the migrated note, and the facts.
private struct GrantDetails: View {
    var grant: KeyBackupGrant
    var node: Node
    var names: [Int64: String]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                StatusBadge(label: KeyBackupGrantCopy.stateTitle(grant.state), tone: tone)
                Text(KeyBackupGrantCopy.stateDetail(grant.state, node: node.displayName))
                    .font(.secondaryText)
                    .foregroundStyle(.fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if grant.isMigrated, grant.isLive {
                Callout(tone: .info, systemImage: "arrow.up.circle") {
                    Text(KeyBackupGrantCopy.migratedNote)
                }
            }
            DefinitionList(items: items, termWidth: 106)
        }
    }

    private var tone: StatusTone {
        switch grant.state {
        case .active: .ok
        case .suspended, .inactive: .warn
        case .revoked(_, .turnedOff): .unknown
        case .revoked: .warn
        }
    }

    private var items: [(term: String, value: String)] {
        let vaults = KeyBackupGrantCopy.vaults(grant.vaultIDs, names: names)
        var items: [(term: String, value: String)] = [
            ("Vaults", vaults.isEmpty ? "None" : vaults.joined(separator: ", ")),
            ("From", KeyBackupGrantCopy.origin(grant.origin)),
            ("Since", grant.createdAt.formatted(date: .abbreviated, time: .shortened)),
        ]
        if let confirmed = grant.confirmedAt {
            items.append(("Confirmed", confirmed.formatted(date: .abbreviated, time: .shortened)))
        }
        items.append(("Last used", grant.lastUsedAt.map { Format.relative($0) } ?? KeyBackupGrantCopy.neverUsed))
        switch grant.state {
        case .suspended(let since): items.append(("Paused", since.formatted(date: .abbreviated, time: .shortened)))
        case .revoked(let at, _): items.append(("Revoked", at.formatted(date: .abbreviated, time: .shortened)))
        case .active, .inactive: break
        }
        return items
    }
}
