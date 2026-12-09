#if DEBUG
import Foundation
import VHContract
import VHTransport

/// PREVIEW DATA, DEBUG only: what "Home lab" answers for opaque copies (`mirror.opaque.*`), beside
/// ``MirrorsPreviewData``. "Offsite (preview)" offers "Tax Records (preview)" here; this server publishes "Documents
/// (preview)" (up to date) and "Photo Library (preview)" (behind, the link down) to Offsite, has offered it "Projects
/// (preview)", and keeps "Old Laptop (preview)", closed, after Offsite ended it. As the server answers a paired device
/// without an approval: offering asks the keys step-up, and removing a copy (here or there) the data-destroy one.
/// Accept, decline, cancel, sync now and ending with the copy kept there answer. Nothing is remembered between answers.
nonisolated enum OpaqueCopiesPreviewData: PreviewFeature {
    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any?
    {
        switch command {
        case .mirrorOpaqueList, .mirrorOpaqueAccept, .mirrorOpaqueDecline, .mirrorOpaqueCancel, .mirrorOpaqueSync,
             .mirrorOpaqueEnd, .mirrorOpaqueRemove, .mirrorOpaqueOffer:
            guard transport.scenario == .full else { throw .denied("only super admins may manage opaque copies") }
        default:
            return nil
        }
        switch command {
        case .mirrorOpaqueList:
            return try decode(Ws.Mirror.Opaque.List.Response.self, #"{"links": [\#(rows.joined(separator: ","))]}"#)
        case .mirrorOpaqueAccept:
            return try decode(Ws.Mirror.Opaque.Accept.Response.self,
                              #"{"link": \#(link(9, "Tax Records (preview)", side: "host", state: "linked"))}"#)
        case .mirrorOpaqueDecline:
            return try decode(Ws.Mirror.Opaque.Decline.Response.self,
                              #"{"link": \#(link(9, "Tax Records (preview)", side: "host", state: "declined"))}"#)
        case .mirrorOpaqueCancel:
            return try decode(Ws.Mirror.Opaque.Cancel.Response.self,
                              #"{"link": \#(link(7, "Projects (preview)", state: "cancelled", vaultID: 4))}"#)
        case .mirrorOpaqueSync:
            return try decode(Ws.Mirror.Opaque.Sync.Response.self,
                              #"{"link": \#(link(5, "Documents (preview)", state: "linked", vaultID: 2, publish: publish("publishing")))}"#)
        case .mirrorOpaqueEnd:
            let p = payload as? Ws.Mirror.Opaque.End.Payload
            if p?.removeCopy == true {
                throw .stepUpRequired(WsStepUp(family: "data.destroy", target: "mirror.opaque.end:5", methods: ["console_approval"]),
                                      message: "This needs a person's approval: approve it on this device or in the web console")
            }
            return try decode(Ws.Mirror.Opaque.End.Response.self,
                              #"{"link": \#(link(5, "Documents (preview)", state: "ending", vaultID: 2, told: false, removeCopy: "false"))}"#)
        case .mirrorOpaqueRemove:
            throw .stepUpRequired(WsStepUp(family: "data.destroy", target: "mirror.opaque.remove:3", methods: ["console_approval"]),
                                  message: "This needs a person's approval: approve it on this device or in the web console")
        case .mirrorOpaqueOffer:
            let id = (payload as? Ws.Mirror.Opaque.Offer.Payload)?.vaultID ?? 0
            throw .stepUpRequired(WsStepUp(family: "keys", target: "mirror.opaque.offer:\(id)", methods: ["console_approval"]),
                                  message: "This needs a person's approval: approve it on this device or in the web console")
        default:
            return nil
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws(WsError) -> T {
        do {
            return try JSONDecoder().decode(T.self, from: Data(json.utf8))
        } catch {
            throw .contractMismatch("preview \(T.self): \(error)")
        }
    }

    private static var rows: [String] {
        let now = PreviewData.now
        return [
            link(9, "Tax Records (preview)", side: "host", state: "pending"),
            link(7, "Projects (preview)", state: "offered", vaultID: 4),
            link(6, "Photo Library (preview)", state: "linked", vaultID: 1,
                 publish: publish("behind", reason: "peer_link_down", detail: "the link to the server is down",
                                  generation: 41, chain: 43, next: now + 240, attempts: 3)),
            link(5, "Documents (preview)", state: "linked", vaultID: 2, publish: publish("current", incomplete: 12)),
            link(3, "Old Laptop (preview)", side: "host", state: "ended", vaultID: 31),
        ]
    }

    private static func link(_ id: Int64, _ name: String, side: String = "core", state: String, vaultID: Int64? = nil,
                             told: Bool = true, removeCopy: String = "null", publish: String = "null") -> String {
        let now = PreviewData.now
        return """
            {"id": \(id), "link_uid": "preview-link-\(id)", "side": "\(side)", "peer_id": 1,
             "peer": {"id": 1, "node_id": "\(PreviewData.offsiteNodeID)", "name": "Offsite (preview)", "revoked": false},
             "vault_uid": "PREVIEWPREVIEWPREVIEWPREV\(id)", "vault_id": \(vaultID.map(String.init) ?? "null"),
             "display_name": "\(name)", "size_bytes": \(1_200_000_000 * id), "retention": 5, "retention_override": false,
             "owner_node_id": "\(side == "core" ? "preview-home-lab" : PreviewData.offsiteNodeID)",
             "owner_key_fingerprint": "\(String(repeating: "c3", count: 32))", "state": "\(state)", "told": \(told),
             "reason": null, "detail": null, "attempts": 0, "last_error": null, "created_at": \(now - 86_400 * id),
             "updated_at": \(now - 600), "expires_at": \(now + 86_400 * 6),
             "linked_at": \(state == "offered" || state == "pending" ? "null" : String(now - 86_400 * (id - 1))),
             "finished_at": null, "remove_copy": \(removeCopy), "copy": \(state == "ended" ? "\"kept\"" : "null"),
             "purge_copy": null,
             "boundary": {"version": "opaque.v1", "holds": ["ciphertext", "sizes", "hashes", "display_name", "owner_node_id", "key_fingerprint"], "never": ["keys", "names", "paths"]},
             "publish": \(publish)}
            """
    }

    private static func publish(_ state: String, reason: String? = nil, detail: String? = nil, generation: Int64 = 17,
                                chain: Int64 = 17, next: Int64? = nil, attempts: Int64 = 0,
                                incomplete: Int64? = nil) -> String {
        let now = PreviewData.now
        let quoted: (String?) -> String = { $0.map { "\"\($0)\"" } ?? "null" }
        return """
            {"state": "\(state)", "reason": \(quoted(reason)), "detail": \(quoted(detail)), "generation": \(generation),
             "chain_generation": \(chain), "published_at": \(now - 1_800), "objects_sent": 1204, "bytes_sent": 2400000000,
             "objects_held": 1204, "bytes_held": 2400000000, "retention": 5,
             "incomplete_through": \(incomplete.map(String.init) ?? "null"), "not_before": null,
             "next_attempt_at": \(next.map(String.init) ?? "null"), "attempts": \(attempts),
             "behind_since": \(state == "behind" ? String(now - 3_600) : "null"), "history": "not_included"}
            """
    }
}
#endif
