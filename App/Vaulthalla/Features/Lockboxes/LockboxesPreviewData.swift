#if DEBUG
import Foundation
import Synchronization
import VHCloud
import VHContract
import VHCore
import VHNodes
import VHTransport

/// PREVIEW DATA, DEBUG only: lockboxes for `#Preview`s and `DebugSnapshot`, one or more in every state. "Home lab
/// (preview)" has them; "Studio (preview)" is a legacy node and shows no Lockboxes section. Titles say "(preview)".
///
/// This Mac "holds" the keys of the open and sealed ones in an in-memory store (`keyStore(for:)`), so Open is offered;
/// opening fails, since the preview transport carries no sealed envelope (`sendSensitive`).
nonisolated enum LockboxesPreviewData: PreviewFeature {
    static let now = Int64(Date.now.timeIntervalSince1970)
    static let waitingID = "0b6f7a52-2f7e-4b8e-9a0c-6a1d1d0e0a01"
    static let readyID = "0b6f7a52-2f7e-4b8e-9a0c-6a1d1d0e0a02"
    static let elsewhereID = "0b6f7a52-2f7e-4b8e-9a0c-6a1d1d0e0a03"
    static let collectedID = "0b6f7a52-2f7e-4b8e-9a0c-6a1d1d0e0a04"
    static let revokedID = "0b6f7a52-2f7e-4b8e-9a0c-6a1d1d0e0a05"
    static let expiredID = "0b6f7a52-2f7e-4b8e-9a0c-6a1d1d0e0a06"
    static let lostID = "0b6f7a52-2f7e-4b8e-9a0c-6a1d1d0e0a07"

    private static let rows = Mutex(LockboxesPreviewData.seed)
    private static let stores = Mutex([String: LockboxKeyStore]())

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any?
    {
        let full = transport.scenario == .full
        switch command {
        case .lockboxList:
            return Ws.Lockbox.List.Response(lockboxes: full ? rows.withLock { $0 } : [])
        case .lockboxGet:
            guard let id = (payload as? Ws.Lockbox.Get.Payload)?.id else { throw .invalid("Bad payload.") }
            var row = try find(id)
            row.template = templates[id] ?? (try? template(title: row.title).text)
            return Ws.Lockbox.Get.Response(lockbox: row)
        case .lockboxCreate:
            guard full else { throw .denied("Permission denied: this account may not create lockboxes.") }
            guard let create = payload as? Ws.Lockbox.Create.Payload else { throw .invalid("Bad payload.") }
            let id = UUID().uuidString.lowercased()
            let parsed = try? LockboxTemplate.parse(create.template)
            let expires = create.expiresInSeconds?.wrapped ?? 7 * 86_400
            let row = WsModel.Lockbox(
                id: id, ownerID: 11, title: parsed?.title ?? "Lockbox", template: create.template,
                templateSha256: hex(LBX1.templateSHA256(create.template)), state: WsModel.Lockbox.State.open,
                openerKind: create.opener.kind.rawValue, openerKeySha256: create.opener.keySha256,
                createdAt: Int64(Date.now.timeIntervalSince1970), expiresAt: Int64(Date.now.timeIntervalSince1970) + expires)
            rows.withLock { $0.insert(row, at: 0) }
            let token = "vhl_\(id)_" + String(repeating: "p", count: 52)
            return Ws.Lockbox.Create.Response(lockbox: row, publicToken: token, publicURLPath: "/lockbox#\(token)")
        case .lockboxRevoke:
            guard let id = (payload as? Ws.Lockbox.Revoke.Payload)?.id else { throw .invalid("Bad payload.") }
            return Ws.Lockbox.Revoke.Response(lockbox: try settle(id, to: WsModel.Lockbox.State.revoked,
                                                                  from: [WsModel.Lockbox.State.open, WsModel.Lockbox.State.sealed]))
        case .lockboxPurge:
            guard let id = (payload as? Ws.Lockbox.Purge.Payload)?.id else { throw .invalid("Bad payload.") }
            return Ws.Lockbox.Purge.Response(lockbox: try settle(id, to: WsModel.Lockbox.State.collected,
                                                                 from: [WsModel.Lockbox.State.sealed]))
        case .lockboxDelete:
            guard let id = (payload as? Ws.Lockbox.Delete.Payload)?.id else { throw .invalid("Bad payload.") }
            _ = try find(id)
            rows.withLock { $0.removeAll { $0.id == id } }
            return Ws.Lockbox.Delete.Response(id: id, deleted: true)
        default:
            return nil
        }
    }

    /// This Mac's lockbox keys for a preview node, in memory: the open and sealed preview lockboxes have one.
    static func keyStore(for node: NodeID) -> LockboxKeyStore {
        stores.withLock { stores in
            if let existing = stores[node.rawValue] { return existing }
            let store = LockboxKeyStore(items: MemoryAccountItemStore())
            for id in [waitingID, readyID] {
                let key = LockboxSoftwareKey()
                let text = templates[id] ?? ""
                try? store.save(LockboxKeyItem(nodeID: node, lockboxID: id, kind: .software,
                                               storedRepresentation: key.storedRepresentation,
                                               publicKey: key.publicKey, template: text))
            }
            stores[node.rawValue] = store
            return store
        }
    }

    // MARK: Seed

    private static let templates: [String: String] = [
        waitingID: (try? template(title: "Wi-Fi at the office (preview)", preset: .wifi).text) ?? "",
        readyID: (try? template(title: "Router admin (preview)", preset: .websiteLogin, note: true).text) ?? "",
        expiredID: (try? template(title: "Staging database (preview)", preset: .database).text) ?? "",
        lostID: (try? template(title: "Payments API key (preview)", preset: .apiKey).text) ?? "",
    ]

    private static func template(title: String, preset: LockboxPreset = .websiteLogin, note: Bool = false)
        throws -> BuiltLockboxTemplate
    {
        var builder = LockboxTemplateBuilder(preset: preset, from: "Ada (preview)",
                                             message: "Thanks! This link works once.")
        builder.title = title
        builder.allowNote = note
        return try builder.build()
    }

    private static var seed: [WsModel.Lockbox] {
        let day: Int64 = 86_400
        func row(_ id: String, _ title: String, _ state: String, opener: String = "device", created: Int64,
                 expires: Int64, sealed: Int64? = nil, until: Int64? = nil, closed: Int64? = nil) -> WsModel.Lockbox {
            WsModel.Lockbox(id: id, ownerID: 11, title: title,
                            templateSha256: hex(LBX1.templateSHA256(templates[id] ?? title)), state: state,
                            openerKind: opener, openerDeviceID: opener == "device" ? 7 : nil,
                            openerKeySha256: String(repeating: "0", count: 64), createdAt: now - created,
                            expiresAt: now + expires, sealedAt: sealed.map { now - $0 },
                            sealedUntil: until.map { now + $0 }, closedAt: closed.map { now - $0 },
                            submitterAddress: sealed == nil ? nil : "203.0.113.24",
                            submitterUserAgent: sealed == nil ? nil : "Safari on macOS")
        }
        typealias S = WsModel.Lockbox.State
        return [
            row(readyID, "Router admin (preview)", S.sealed, created: 2 * 3600, expires: 6 * day, sealed: 600,
                until: 7 * day),
            row(waitingID, "Wi-Fi at the office (preview)", S.open, created: 3 * 3600, expires: 3 * day),
            row(elsewhereID, "Registrar login (preview)", S.sealed, opener: "console", created: day, expires: 5 * day,
                sealed: 3600, until: 6 * day),
            row(collectedID, "Backup encryption key (preview)", S.collected, created: 4 * day, expires: -2 * day,
                sealed: 3 * day, closed: 3 * day - 600),
            row(revokedID, "Old VPN account (preview)", S.revoked, created: 6 * day, expires: day, closed: 5 * day),
            row(expiredID, "Staging database (preview)", S.expired, created: 9 * day, expires: -2 * day,
                closed: 2 * day),
            row(lostID, "Payments API key (preview)", S.lost, created: 12 * day, expires: -5 * day, sealed: 8 * day,
                closed: 7 * day),
        ]
    }

    private static func find(_ id: String) throws(WsError) -> WsModel.Lockbox {
        guard let row = rows.withLock({ $0.first { $0.id == id } }) else { throw .notFound("No such lockbox.") }
        return row
    }

    private static func settle(_ id: String, to state: String, from allowed: [String]) throws(WsError) -> WsModel.Lockbox {
        var row = try find(id)
        guard allowed.contains(row.state) else { throw .refused(code: "lockbox_closed", message: "It is already closed.") }
        row.state = state
        row.closedAt = Int64(Date.now.timeIntervalSince1970)
        rows.withLock { list in list = list.map { $0.id == id ? row : $0 } }
        return row
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
#endif
