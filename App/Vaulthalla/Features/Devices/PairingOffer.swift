import Foundation
import VHContract
import VHCore
import VHNodes

/// Whether a node's screens offer "Pair Another Device…", from what the node said (`auth.isAuthenticated` for the
/// account this Mac acts as, `device.list` for this Mac's own device, `meta.hello` for the commands). The node enforces
/// every rule; this only keeps the action away from those it would refuse. The views observe the two queries.
@MainActor
enum PairingOffer {
    static func session(_ queries: NodeQueries) -> NodeQuery<Ws.Auth.IsAuthenticated> {
        queries.query(Ws.Auth.IsAuthenticated.self)
    }

    /// The account's own devices (the same key the Devices screen's "Your Devices" reads).
    static func devices(_ queries: NodeQueries) -> NodeQuery<Ws.Device.List> {
        queries.query(Ws.Device.List.self, .init(all: nil))
    }

    static func availability(node: Node, status: NodeConnectionStatus, queries: NodeQueries)
        -> DevicePairingApproval.Availability
    {
        var deviceID: String?
        if case .paired(_, let id, _) = node.pairing { deviceID = id }
        var support: [WsCommand: ProtocolSupport] = [:]
        for command in DevicePairingApproval.commands { support[command] = queries.supports(command: command) }
        let facts = DevicePairingApproval.Facts(
            isPaired: node.pairing.isPaired, isOnline: status == .online, commandSupport: support,
            account: session(queries).value?.user.map(DevicePairingApproval.Account.init),
            thisDevice: .init(devices: devices(queries).value?.devices, deviceID: deviceID))
        return DevicePairingApproval.availability(facts)
    }

    /// Why it isn't offered, when that is worth saying (nil while the node hasn't answered, or it is offline).
    static func explanation(_ availability: DevicePairingApproval.Availability, node: String) -> String? {
        guard case .hidden(let reason) = availability else { return nil }
        return switch reason {
        case .olderNode: "\(node) runs a Vaulthalla that can't pair devices from Desktop: update it, or use its web console."
        case .accountCannotPair: "The account this Mac acts as on \(node) can't pair devices."
        case .limitedDevice: "This Mac's pairing with \(node) is limited, so it can't pair other devices."
        case .notPaired, .offline, .waitingForNode: nil
        }
    }
}
