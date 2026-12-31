import Foundation
import SwiftUI
import VHContract
import VHNodes
import VHTransport

/// A vault the Files picker offers.
struct VaultChoice: Identifiable, Hashable {
    enum Access: Hashable {
        /// The account may list the vault's root: the browser can open it.
        case browse
        /// Only its settings (admin vault View): listed so it isn't a mystery, but it can't be opened here.
        case manageOnly
        /// Reached (owner, a role) without either: a role that grants nothing at the root, or ownership alone.
        case none
    }

    var id: Int64
    var name: String
    var owner: String?
    var isActive: Bool
    var access: Access
    /// The daemon's reasons (`owner`, `vault_role`, `group_role`, `admin_policy`, `super_admin`); empty from the
    /// older list.
    var via: [String]
    /// Its identity check (the server's design/core/identity-gates.md); nil from a node without them.
    var identityCheck: WsModel.VaultIdentityCheck?

    var canOpen: Bool { access == .browse && isActive }

    /// Why the account reaches it, for a tooltip ("You own it · Your vault role").
    var reasons: String {
        via.map { reason in
            switch reason {
            case "owner": "You own it"
            case "vault_role": "Your vault role"
            case "group_role": "A group's vault role"
            case "admin_policy": "Your admin role"
            case "super_admin": "Super admin"
            default: reason
            }
        }
        .joined(separator: " · ")
    }

    init(_ row: WsModel.AccessibleVault) {
        id = row.id
        name = row.name
        owner = row.owner.isEmpty ? nil : row.owner
        isActive = row.isActive
        // A protected vault lists `browse` false until this Mac's sign-in passed its identity check: it opens to the
        // check in place (a role that grants nothing at the root is refused after the check, as before).
        let waitsForCheck = row.identityCheck.map { $0.required && !$0.verified } ?? false
        access = row.browse || waitsForCheck ? .browse : (row.manage ? .manageOnly : .none)
        via = row.via
        identityCheck = row.identityCheck
    }

    /// `storage.vault.list` (a daemon without the accessible list): what it lists, the account may manage; whether it
    /// may browse is only known by trying, as before.
    init(legacy vault: WsModel.Vault) {
        id = vault.id
        name = vault.name
        owner = vault.owner.flatMap { $0.isEmpty ? nil : $0 }
        isActive = vault.isActive
        access = .browse
        via = []
        identityCheck = vault.identityCheck
    }
}

/// The picker's source: `storage.vault.accessible.list` (every vault the account reaches, with what it may do there,
/// decided by the daemon's own permission checks), or `storage.vault.list` when the daemon predates it: its
/// `meta.hello` doesn't list the command, or (a legacy node, which lists nothing) it answers "Unknown command".
@MainActor
struct VaultChoices {
    let accessible: NodeQuery<Ws.Storage.Vault.Accessible.List>
    let legacy: NodeQuery<Ws.Storage.Vault.List>
    private let support: ProtocolSupport

    init(queries: NodeQueries) {
        accessible = queries.query(Ws.Storage.Vault.Accessible.List.self)
        legacy = queries.query(Ws.Storage.Vault.List.self)
        support = queries.supports(command: .storageVaultAccessibleList)
    }

    /// The daemon doesn't know the accessible list: read the older one instead.
    var usesLegacy: Bool {
        switch support {
        case .yes: return false
        case .no: return true
        case .unknown:
            if case .failed(let error) = accessible.state { return error.isUnknownCommand }
            return false
        }
    }

    /// Keeps whichever list the node answers fresh while a view shows it (`.task(id: observation)`).
    func observe() async {
        if usesLegacy { await legacy.observe() } else { await accessible.observe() }
    }

    /// Changes when ``observe()`` should restart: another node's queries, or the other list.
    var observation: Observation { Observation(query: ObjectIdentifier(accessible), legacy: usesLegacy) }

    struct Observation: Hashable {
        var query: ObjectIdentifier
        var legacy: Bool
    }

    var state: QueryState<[VaultChoice]> {
        if usesLegacy {
            return switch legacy.state {
            case .idle: .idle
            case .loading: .loading
            case .failed(let error): .failed(error)
            case .loaded(let value, let at): .loaded(value.vaults.map(VaultChoice.init(legacy:)), at: at)
            }
        }
        return switch accessible.state {
        case .idle: .idle
        case .loading: .loading
        case .failed(let error): .failed(error)
        case .loaded(let value, let at): .loaded(value.vaults.map(VaultChoice.init), at: at)
        }
    }

    var choices: [VaultChoice] {
        if case .loaded(let choices, _) = state { return choices }
        return []
    }

    /// Vaults the browser can open.
    var openable: [VaultChoice] { choices.filter(\.canOpen) }

    /// Vaults listed but not openable here: management only, no file access, or inactive.
    var unopenable: [VaultChoice] { choices.filter { !$0.canOpen } }

    func refresh() async {
        if usesLegacy { await legacy.refresh() } else { await accessible.refresh() }
    }

}

// MARK: - Vaults

/// Files' vaults for the menu bar's Node ▸ Vault (⌃⌘1…⌃⌘9), published while Files shows (`focusedSceneValue`).
struct FilesVaultMenu {
    struct Entry: Identifiable {
        var id: Int64
        var name: String
    }

    var entries: [Entry]
    var current: Int64?
    var open: (Int64) -> Void
    var openByID: () -> Void

    /// ⌃⌘1…⌃⌘9 for the first nine vaults, as ⌘1…⌘9 pick the first nine nodes.
    static func shortcut(_ position: Int) -> KeyboardShortcut? {
        guard (0..<9).contains(position) else { return nil }
        return KeyboardShortcut(KeyEquivalent(Character(String(position + 1))), modifiers: [.command, .control])
    }

    static func shortcutText(_ position: Int) -> String? {
        (0..<9).contains(position) ? "⌃⌘\(position + 1)" : nil
    }
}

private struct FilesVaultMenuKey: FocusedValueKey {
    typealias Value = FilesVaultMenu
}

extension FocusedValues {
    var filesVaultMenu: FilesVaultMenu? {
        get { self[FilesVaultMenuKey.self] }
        set { self[FilesVaultMenuKey.self] = newValue }
    }
}

/// One vault in the Files chooser: its name and owner, and the shortcut that opens it.
struct VaultChooserRow: View {
    var vault: VaultChoice
    var shortcut: String?
    /// Its identity check's state (a protected vault shows its lock).
    var lock: VaultLockState = .unprotected
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive")
                    .font(.system(size: 15))
                    .foregroundStyle(.accentText)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vault.name)
                        .font(.bodyText.weight(.medium))
                        .foregroundStyle(.fg)
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                VaultLockBadge(state: lock)
                if let shortcut {
                    Text(shortcut)
                        .font(.secondaryCode)
                        .foregroundStyle(.fgFaint)
                }
                Image(systemName: "chevron.right")
                    .font(.secondaryText.weight(.semibold))
                    .foregroundStyle(.fgFaint)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 9)
            .background(hovering ? Color.surface2 : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Open \(vault.name)")
        .accessibilityHint(detail ?? "")
    }

    private var detail: String? {
        let parts = [vault.owner.map { "Owner: \($0)" }, vault.reasons.isEmpty ? nil : vault.reasons].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
