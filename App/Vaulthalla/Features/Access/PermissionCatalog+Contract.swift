import Foundation
import VHContract

/// The daemon's permissions in the shared role editor (Features/RoleEditing): the Servers space maps each
/// `WsModel.Permission` onto ``PermissionEntry`` and otherwise calls the catalog as before.
extension WsModel.Permission {
    nonisolated var entry: PermissionEntry {
        PermissionEntry(qualified: qualified, description: description, bitPosition: bitPosition, value: value)
    }
}

extension PermissionCatalog {
    /// Groups in catalog order (unknown groups last), items in the server's bit order.
    nonisolated static func groups(_ kind: RoleKind, _ permissions: [WsModel.Permission]) -> [Group] {
        groups(kind, permissions.map(\.entry))
    }

    /// The `{qualified, value}` map of a role's exported permissions.
    nonisolated static func snapshot(_ permissions: [WsModel.Permission]) -> [String: Bool] {
        snapshot(permissions.map(\.entry))
    }
}
