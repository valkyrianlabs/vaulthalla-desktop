import Foundation

/// Every sentence about this Mac's key-backup grants, in plain words: what a grant covers, where it came from, its
/// state and what brings it back, and what revoking it means. The meaning is the server's (docs/admin/devices.md,
/// "Approvals And Key-Backup Grants"); the web console's **Devices › My devices** is where a grant is confirmed or
/// turned on, so that is where the words send a person. Desktop asks for no approval here.
public enum KeyBackupGrantCopy {
    public static let title = "Key Backup From This Mac"
    public static let subtitle =
        "The vaults whose keys this Mac backs up to 1Password on its own, under the grant the node gave it."
    public static let consolePlace = "the node’s web console (Devices › My devices)"

    // MARK: State

    public static func stateTitle(_ state: KeyBackupGrant.State) -> String {
        switch state {
        case .active: "Active"
        case .suspended: "Paused"
        case .revoked: "Revoked"
        case .inactive: "Not active"
        }
    }

    /// What the state means, and what brings it back when it isn't active.
    public static func stateDetail(_ state: KeyBackupGrant.State, node: String) -> String {
        switch state {
        case .active:
            "This Mac backs up the keys of these vaults to 1Password without asking, on every reconnect and after every key rotation."
        case .suspended:
            "More than 60 vault keys were exported in an hour, so \(node) paused the grant: each backup from this Mac needs an approval until the grant is confirmed again. Confirm it in \(consolePlace) to resume."
        case .revoked(_, let reason):
            "\(revokedReason(reason)) Backup from this Mac stopped; nothing already stored in 1Password was touched. \(comesBack(reason))"
        case .inactive:
            "\(node) doesn’t back up keys under this grant right now. \(consolePlace.capitalizedFirst) shows why."
        }
    }

    public static func revokedReason(_ reason: KeyBackupGrant.RevokeReason) -> String {
        switch reason {
        case .turnedOff: "Key backup was turned off for this Mac."
        case .deviceRevoked: "This Mac’s pairing was revoked on the node."
        case .accountDeactivated: "The account this Mac acts for was deactivated."
        case .exportPermissionLost: "The account this Mac acts for lost the permission to export vault keys."
        case .recoveryCodeSignIn: "Someone signed in to the account with a recovery code, which ends every key-backup grant."
        case .adminReset: "An admin reset the account’s multi-factor sign-in, which ends every key-backup grant."
        case .cliReset: "The account’s multi-factor sign-in was reset with vh on the node, which ends every key-backup grant."
        case .deviceIdle: "This Mac hadn’t connected to the node for 90 days."
        case .other(let code?): "The grant ended (\(code))."
        case .other(nil): "The grant ended."
        }
    }

    /// What brings a revoked grant back: always a new grant, never the old one.
    public static func comesBack(_ reason: KeyBackupGrant.RevokeReason) -> String {
        let turnOn = "turn key backup on for this Mac in \(consolePlace); that makes a new grant."
        return switch reason {
        case .deviceRevoked: "Pair this Mac again, then \(turnOn)"
        case .accountDeactivated: "Once an admin reactivates the account, \(turnOn)"
        case .exportPermissionLost: "Once the account may export encryption keys again, \(turnOn)"
        case .recoveryCodeSignIn: "When the recovery cooldown is over, \(turnOn)"
        default: turnOn.capitalizedFirst
        }
    }

    /// The badge line for the Settings summary and lists.
    public static func shortState(_ status: KeyBackupGrantStatus) -> String {
        switch status {
        case .grant(let grant): stateTitle(grant.state)
        case .none: "No grant"
        case .unsupported: "Not available"
        case .unknown: "Unknown"
        }
    }

    // MARK: Where it came from

    public static func origin(_ origin: KeyBackupGrant.Origin) -> String {
        switch origin {
        case .approved(.thisMac?): "Turned on from this Mac, approved with Touch ID"
        case .approved(.consoleApproval?): "Turned on from this Mac, approved in the web console with a passkey"
        case .approved(.passkey?): "Turned on in the web console with a passkey"
        case .approved(.passwordAndCode?): "Turned on in the web console with a password and authenticator code"
        case .approved(.other?), .approved(nil): "Turned on with a person’s approval"
        case .migrated: "Carried over when Vaulthalla on the node was upgraded"
        case .other(let raw): "Origin “\(raw)”"
        }
    }

    /// Under a live migrated grant: it was never confirmed.
    public static let migratedNote =
        "This grant was carried over at the upgrade that introduced grants, with exactly the vaults this Mac could back up then, and nobody has confirmed it since. Confirm it in \(consolePlace), or stop it here."

    public static let neverUsed = "Not used yet"

    // MARK: Vaults

    /// The covered vaults by name, in the grant's order; a vault the node didn't list by name reads as its id.
    public static func vaults(_ ids: [Int64], names: [Int64: String]) -> [String] {
        ids.map { names[$0] ?? "Vault \($0)" }
    }

    public static func vaultCount(_ count: Int) -> String {
        count == 1 ? "1 vault" : "\(count) vaults"
    }

    // MARK: No grant

    public static func noGrant(node: String) -> String {
        "This Mac has no key-backup grant on \(node), so each key backup from it needs an approval. To back up without asking, turn key backup on for this Mac in \(consolePlace)."
    }

    public static func unsupported(node: String) -> String {
        "\(node)’s Vaulthalla has no key-backup grants. Update Vaulthalla on the node to see and manage them here."
    }

    // MARK: Revoking

    public static let revokeButton = "Stop Backup…"
    public static let revokeConfirm = "Stop Backup"

    public static func revokeTitle(node: String) -> String { "Stop key backup from this Mac on \(node)?" }

    public static func revokeMessage(node: String, vaults: Int) -> String {
        "This Mac stops backing up the keys of \(vaultCount(vaults)) on \(node) to 1Password. Nothing already stored in 1Password is touched. The grant can’t be resumed: to back up again, turn key backup on for this Mac in \(consolePlace), which makes a new grant."
    }

    public static func revoked(node: String) -> String {
        "Key backup from this Mac stopped on \(node). Nothing in 1Password was touched."
    }

    // MARK: Settings summary

    /// One node's line in the summary.
    public struct Entry: Sendable, Hashable {
        public var node: String
        public var status: KeyBackupGrantStatus

        public init(node: String, status: KeyBackupGrantStatus) {
            self.node = node
            self.status = status
        }
    }

    /// The one line under Settings: what this Mac backs up keys for across its paired nodes, and what needs a look.
    /// "Backs up keys for 5 vaults on 2 nodes. Paused on Offsite. 1 node hasn’t answered."
    public static func summary(_ entries: [Entry]) -> String {
        if entries.isEmpty { return "No paired nodes." }
        var active = 0
        var vaults = 0
        var paused: [String] = []
        var ended: [String] = []
        var unknown = 0
        for entry in entries {
            switch entry.status {
            case .grant(let grant):
                switch grant.state {
                case .active:
                    active += 1
                    vaults += grant.vaultIDs.count
                case .suspended, .inactive: paused.append(entry.node)
                case .revoked: ended.append(entry.node)
                }
            case .none, .unsupported: break
            case .unknown: unknown += 1
            }
        }
        var parts: [String] = []
        if active > 0 {
            parts.append("Backs up keys for \(vaultCount(vaults)) on \(active == 1 ? "1 node" : "\(active) nodes").")
        } else if unknown < entries.count {
            parts.append("Backs up keys on no node without asking.")
        }
        if !paused.isEmpty { parts.append("Paused on \(paused.formatted(.list(type: .and))).") }
        if !ended.isEmpty { parts.append("Revoked on \(ended.formatted(.list(type: .and))).") }
        if unknown > 0 {
            parts.append(unknown == entries.count
                ? "Not known yet: no node has answered."
                : "\(unknown == 1 ? "1 node hasn’t" : "\(unknown) nodes haven’t") answered.")
        }
        return parts.joined(separator: " ")
    }
}

extension String {
    fileprivate var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
