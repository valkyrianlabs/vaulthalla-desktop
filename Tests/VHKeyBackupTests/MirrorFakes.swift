import Foundation
import Synchronization
import VHContract
import VHCore
import VHKeyBackup
import VHNodes
import VHOnePassword
import VHTransport

// Fakes for the one-item-per-vault tests (desktop#175): nodes holding a core and its mirrors, and a 1Password that
// follows the helper's rules (only the core's own upsert adds keys to its item; a reconcile never adds one) (Helpers/vaulthalla-1password/internal/backup/placement.go, tested there in Go). Every key
// is 32 copies of one byte; a key check is a function of the vault id, the version and that byte, as the real one is
// of the key (the vault id is what makes the same key's checks differ between a core and its mirror).

func fakeCheck(vault: String, version: Int, byte: UInt8) -> String { "kc-\(vault)-v\(version)-k\(byte)" }

func attestation(_ n: UInt8) -> KeyAttestation {
    KeyAttestation(keyID: Int64(n), signature: Data(repeating: n, count: 64).base64EncodedString())
}

extension SecretBytes {
    var firstByte: UInt8 { withUnsafeBytes { $0.first ?? 0 } }
}

/// A paired node: its vaults' key statuses, its mirror relationships, exports, confirmations and imports.
final class FakeKeyNode: NodeTransport {
    struct Vault {
        var name: String
        var uid: String?
        /// Key byte per version this node holds and needs.
        var keys: [Int: UInt8]
        var current: Int
        var exported: Int? = nil
        /// Where each version came from: (core node id, core vault id, anchor). nil: minted here.
        var origins: [Int: (node: String, vault: Int64, anchor: String)] = [:]
        /// This node's attestation per version (the attestation byte).
        var attested: [Int: UInt8] = [:]
    }

    struct State {
        var vaults: [Int64: Vault]
        /// `mirror.list`; nil: refused (not a super admin).
        var mirrors: [MirrorMembership.Row]?
        var sent: [(command: String, payload: JSONValue)] = []
        var imported: [JSONValue] = []
    }

    let id: NodeID
    let serverID: String?
    let name: String
    let state: Mutex<State>

    init(_ id: String, serverID: String?, name: String, vaults: [Int64: Vault], mirrors: [MirrorMembership.Row]?) {
        self.id = NodeID(rawValue: id)
        self.serverID = serverID
        self.name = name
        state = Mutex(State(vaults: vaults, mirrors: mirrors))
    }

    var target: KeyBackupNode { KeyBackupNode(id: id, backupID: serverID ?? id.rawValue, name: name, transport: self) }

    func update(_ vault: Int64, _ change: (inout Vault) -> Void) {
        state.withLock { change(&$0.vaults[vault]!) }
    }

    func vault(_ id: Int64) -> Vault { state.withLock { $0.vaults[id]! } }
    func count(_ command: String) -> Int { state.withLock { $0.sent.filter { $0.command == command }.count } }
    var imports: [JSONValue] { state.withLock { $0.imported } }

    func check(_ vault: Int64, _ version: Int) -> String? {
        let v = self.vault(vault)
        return v.keys[version].map { fakeCheck(vault: String(vault), version: version, byte: $0) }
    }

    func statuses() -> [WsModel.VaultKeyStatus] {
        state.withLock { state in
            state.vaults.sorted { $0.key < $1.key }.map { id, v in
                let versions = Set(v.keys.keys).union([v.current]).sorted(by: >)
                let needed = ([v.current] + versions.filter { $0 != v.current }.sorted()).map { n -> WsModel.VaultKeyNeededVersion in
                    let origin = v.origins[n].map {
                        Nullable.value(WsModel.VaultKeyNeededVersion.Origin(
                            nodeID: $0.node, vaultID: $0.vault, keyID: 1, anchor: $0.anchor, recoveredAt: 1))
                    }
                    return WsModel.VaultKeyNeededVersion(
                        version: Int64(n), keyCheck: v.keys[n].map { fakeCheck(vault: String(id), version: n, byte: $0) },
                        reason: n == v.current ? "current" : "recovery",
                        attestation: v.attested[n].map { WsModel.VaultKeyAttestation(keyID: Int64($0), signature: attestation($0).signature) },
                        origin: origin ?? .null)
                }
                return WsModel.VaultKeyStatus(
                    vaultID: id, vaultName: v.name, deleted: false, version: Int64(v.current),
                    keyCheck: v.keys[v.current].map { fakeCheck(vault: String(id), version: v.current, byte: $0) },
                    keyAvailable: v.keys[v.current] != nil, exportedVersion: v.exported.map(Int64.init),
                    rotationInProgress: false, neededVersions: needed,
                    missingVersions: versions.filter { v.keys[$0] == nil }.map(Int64.init),
                    attestation: v.attested[v.current].map { WsModel.VaultKeyAttestation(keyID: Int64($0), signature: attestation($0).signature) },
                    vaultUid: v.uid.map { .value($0) } ?? .null, nodeID: serverID)
            }
        }
    }

    func send<R: WsRequest>(_ request: R.Type, payload: R.Payload) async throws(WsError) -> R.Response {
        let json: JSONValue
        do {
            json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(payload))
        } catch {
            throw .error("payload didn't encode")
        }
        state.withLock { $0.sent.append((R.command.rawValue, json)) }
        let answer: any Encodable
        switch R.command {
        case .vaultKeysStatus:
            answer = Ws.Vault.Keys.Status.Response(vaults: statuses())
        case .mirrorList:
            guard let rows = state.withLock({ $0.mirrors }) else { throw .denied("super admins only") }
            answer = Ws.Mirror.List.Response(vaults: rows.map { row in
                Ws.Mirror.List.Response.Vault(
                    vaultID: row.vaultID, vaultName: "", role: row.role,
                    peer: row.peerNodeID.map { .init(id: 1, nodeID: $0, name: "peer", revoked: false) },
                    state: row.state, rekeyRecommended: false, pendingChanges: 0, linkUp: true)
            })
        case .vaultKeysExportConfirm:
            guard case .integer(let vaultID)? = json["vault_id"], case .integer(let version)? = json["version"],
                  case .string(let sent)? = json["key_check"] else { throw .invalid("confirm") }
            // The node records the backup only for its current version under its own key check.
            guard check(vaultID, Int(version)) == sent, vault(vaultID).current == Int(version) else {
                throw .conflict("key check or version")
            }
            update(vaultID) { $0.exported = Int(version) }
            answer = Ws.Vault.Keys.Export.Confirm.Response(vaultID: vaultID, version: version, exportedAt: 1)
        default:
            throw .error("no answer scripted for \(R.command.rawValue)")
        }
        do {
            return try JSONDecoder().decode(R.Response.self, from: JSONEncoder().encode(answer))
        } catch {
            throw .contractMismatch("\(R.command.rawValue): \(error)")
        }
    }

    func sendSensitive(_ command: WsCommand, payload: SecretBytes) async throws(WsError) -> SecretBytes {
        let json: JSONValue
        do {
            json = try payload.withUnsafeBytes { try JSONDecoder().decode(JSONValue.self, from: Data($0)) }
        } catch {
            throw .error("payload isn't JSON")
        }
        state.withLock { $0.sent.append((command.rawValue, json)) }
        guard case .integer(let vaultID)? = json["vault_id"] else { throw .invalid("vault_id") }
        let data: JSONValue
        switch command {
        case .vaultKeysExport:
            let v = vault(vaultID)
            func key(_ n: Int) -> JSONValue { .string(Data(repeating: v.keys[n]!, count: 32).base64EncodedString()) }
            func att(_ n: Int) -> JSONValue {
                v.attested[n].map { ["key_id": .integer(Int64($0)), "signature": .string(attestation($0).signature)] } ?? .null
            }
            let historical: [JSONValue] = v.keys.keys.filter { $0 != v.current }.sorted().map {
                ["key_version": .integer(Int64($0)), "key": key($0), "key_check": .string(check(vaultID, $0)!),
                 "reason": "recovery", "attestation": att($0), "created_at": .null, "retired_at": .null]
            }
            data = [
                "vault_id": .integer(vaultID), "vault_name": .string(v.name), "key": key(v.current),
                "key_check": .string(check(vaultID, v.current)!), "attestation": att(v.current),
                "key_info": ["type": "AES-256-GCM", "key_size": 32, "key_version": .integer(Int64(v.current)),
                             "iv_size": 12, "tag_size": 16, "iv_gen": "random", "cipher_impl": "x", "hardware_accel": "x",
                             "aad": true, "files_hashed_with": "x", "sealed_by": "x", "created_at": "x",
                             "exported_by": "x", "exported_at": "x", "key_check": .string(check(vaultID, v.current)!),
                             "attestation": att(v.current)],
                "historical_keys": .array(historical),
            ]
        case .vaultKeysImport:
            state.withLock { $0.imported.append(json) }
            data = ["vault_id": .integer(vaultID), "vault_name": .string(vault(vaultID).name), "deleted": false,
                    "mode": "recover", "written": false, "key_available": true, "note": .null, "versions": [],
                    "salvage": .null]
        default:
            throw .error("no answer scripted for \(command.rawValue)")
        }
        let frame: JSONValue = ["command": .string(command.rawValue + ".response"), "status": "OK", "data": data]
        do {
            return SecretBytes(try JSONEncoder().encode(frame))
        } catch {
            throw .error("answer didn't encode")
        }
    }
}

/// 1Password as the helper keeps it: one item per (node, vault), or the vault's canonical item with its mirrors'
/// records; key bytes compared on every write, never changed; the current version never moved back; only the core's own
/// upsert adds keys to its item (a mirror is recorded there only for keys it holds, otherwise its own item takes them).
actor FakeOnePassword: KeyBackupStore {
    struct Version {
        var byte: UInt8
        var check: String
        var state: StoredKeyVersion.State
        var attestation: KeyAttestation?
    }

    struct Placement {
        var nodeID: String
        var nodeName: String
        var vaultUUID: String
        var current: Int
        var needed: [Int]
        var checks: [Int: String]
        var attestations: [Int: KeyAttestation]
    }

    struct Item {
        var id: String
        var vault: String
        var nodeID: String
        var nodeName: String
        var vaultUUID: String
        var vaultName: String
        var current: Int
        var versions: [Int: Version]
        var placements: [Placement] = []
    }

    private(set) var items: [String: Item] = [:]
    private(set) var writes = 0
    private(set) var reconciles = 0
    /// Each upsert's node and the canonical placement it named, in order.
    private(set) var upserts: [(nodeID: String, canonical: PlacementRef?)] = []
    private var nextID = 0

    static func refused(_ code: HelperErrorCode, _ message: String) -> OnePasswordHelperError {
        .refused(code: code, message: message, hint: nil, detail: nil)
    }

    func put(_ item: Item) { items[item.id] = item }

    func checkAccount(_ account: String) async throws -> OnePasswordAccountStatus {
        OnePasswordAccountStatus(account: account, connected: true, vaultCount: 1)
    }

    func ensureVault(title: String) async throws -> OnePasswordVault { OnePasswordVault(id: "op", title: title, created: false) }

    func listItems(onePasswordVaultID: String) async throws -> [BackupItem] {
        items.values.filter { $0.vault == onePasswordVaultID }.sorted { $0.id < $1.id }.map(Self.meta)
    }

    static func meta(_ it: Item) -> BackupItem {
        let versions = it.versions.sorted { $0.key > $1.key }.map {
            StoredKeyVersion(version: $0.key, keyCheck: $0.value.check, state: $0.value.state, attestation: $0.value.attestation)
        }
        let placements = it.placements.map { p in
            BackupPlacement(
                nodeID: p.nodeID, nodeName: p.nodeName, vaultUUID: p.vaultUUID, currentVersion: p.current,
                keyCheck: p.checks[p.current] ?? "", needed: p.needed,
                versions: p.checks.sorted { $0.key > $1.key }.map {
                    StoredKeyVersion(version: $0.key, keyCheck: $0.value,
                                     state: $0.key == p.current ? .current : p.needed.contains($0.key) ? .needed : .retired,
                                     attestation: p.attestations[$0.key])
                },
                // The helper's check of each record against the item's key over the node's vault id.
                issues: p.checks.compactMap { n, check in
                    it.versions[n].map { fakeCheck(vault: p.vaultUUID, version: n, byte: $0.byte) } == check ? nil : "v\(n)"
                })
        }
        return BackupItem(
            itemID: it.id, onePasswordVaultID: it.vault, title: "Vaulthalla · \(it.vaultName) · \(it.nodeName)",
            nodeID: it.nodeID, nodeName: it.nodeName, vaultUUID: it.vaultUUID, vaultName: it.vaultName,
            currentVersion: it.current, keyCheck: it.versions[it.current]?.check ?? "", versions: versions,
            placements: placements)
    }

    private func find(_ vault: String, _ node: String, _ uuid: String) throws -> String? {
        let found = items.values.filter { $0.vault == vault && $0.nodeID == node && $0.vaultUUID == uuid }
        guard found.count <= 1 else { throw Self.refused(.duplicateItem, "duplicate") }
        return found.first?.id
    }

    func upsert(_ b: BackupUpsert) async throws -> BackupUpsertOutcome {
        upserts.append((b.nodeID, b.canonical))
        let bytes = Dictionary(uniqueKeysWithValues: b.versions.map { ($0.version, $0.key.firstByte) })
        for v in b.versions where v.keyCheck != fakeCheck(vault: b.vaultUUID, version: v.version, byte: bytes[v.version]!) {
            throw Self.refused(.keyCheckMismatch, "mismatch")
        }
        let thisNeeds = Set(b.versions.filter(\.needed).map(\.version)).union([b.currentVersion])
        if let canonical = b.canonical, !(canonical.nodeID == b.nodeID && canonical.vaultUUID == b.vaultUUID),
           let canonID = try find(b.onePasswordVaultID, canonical.nodeID, canonical.vaultUUID) {
            var it = items[canonID]!
            for (n, byte) in bytes where it.versions[n].map({ $0.byte != byte }) ?? false {
                throw Self.refused(.versionConflict, "different key for version \(n)")
            }
            if bytes.keys.allSatisfy({ it.versions[$0] != nil }) {
                // Recorded in the core's item: the mirror's record only.
                let before = Self.meta(it)
                var p = it.placements.first { $0.nodeID == b.nodeID && $0.vaultUUID == b.vaultUUID }
                    ?? Placement(nodeID: b.nodeID, nodeName: b.nodeName, vaultUUID: b.vaultUUID, current: 0, needed: [],
                                 checks: [:], attestations: [:])
                if p.current > b.currentVersion { throw Self.refused(.versionConflict, "newer current") }
                p.nodeName = b.nodeName
                p.current = b.currentVersion
                p.needed = thisNeeds.sorted(by: >)
                for v in b.versions {
                    if let check = p.checks[v.version], check != v.keyCheck { throw Self.refused(.versionConflict, "check") }
                    p.checks[v.version] = v.keyCheck
                    if let a = v.attestation { p.attestations[v.version] = a }
                }
                if let i = it.placements.firstIndex(where: { $0.nodeID == b.nodeID && $0.vaultUUID == b.vaultUUID }) {
                    it.placements[i] = p
                } else {
                    it.placements.append(p)
                }
                let written = Self.meta(it) != before
                if written {
                    writes += 1
                    items[it.id] = it
                }
                let view = Self.meta(it).view(nodeID: b.nodeID, vaultUUID: b.vaultUUID)!
                return BackupUpsertOutcome(itemID: it.id, onePasswordVaultID: it.vault, created: false, written: written,
                                           currentVersion: view.currentVersion, keyCheck: view.keyCheck,
                                           storedVersions: view.versions, updatedAt: nil, inCanonicalItem: true)
            }
        }
        // The node's own item.
        let existingID = try find(b.onePasswordVaultID, b.nodeID, b.vaultUUID)
        var it = existingID.flatMap { items[$0] } ?? {
            nextID += 1
            return Item(id: "item\(nextID)", vault: b.onePasswordVaultID, nodeID: b.nodeID, nodeName: b.nodeName,
                        vaultUUID: b.vaultUUID, vaultName: b.vaultName, current: b.currentVersion, versions: [:])
        }()
        let before = Self.meta(it)
        for (n, byte) in bytes where it.versions[n].map({ $0.byte != byte }) ?? false {
            throw Self.refused(.versionConflict, "different key for version \(n)")
        }
        if existingID != nil, it.current > b.currentVersion {
            throw Self.refused(.versionConflict, "newer current")
        }
        let elsewhere = Set(it.placements.flatMap(\.needed))
        for v in b.versions where it.versions[v.version] == nil {
            it.versions[v.version] = Version(byte: bytes[v.version]!, check: v.keyCheck, state: .retired)
        }
        it.current = b.currentVersion
        for (n, var v) in it.versions {
            v.state = n == it.current ? .current : thisNeeds.contains(n) || elsewhere.contains(n) ? .needed : .retired
            if let a = b.versions.first(where: { $0.version == n })?.attestation { v.attestation = a }
            it.versions[n] = v
        }
        let written = existingID == nil || Self.meta(it) != before
        if written {
            writes += 1
            items[it.id] = it
        }
        return BackupUpsertOutcome(itemID: it.id, onePasswordVaultID: it.vault, created: existingID == nil, written: written,
                                   currentVersion: it.current, keyCheck: it.versions[it.current]!.check,
                                   storedVersions: Self.meta(it).versions, updatedAt: nil)
    }

    func attest(_ u: AttestationUpdate) async throws -> AttestationUpdateOutcome {
        guard var it = items[u.itemID] else { throw Self.refused(.notFound, "not found") }
        var stored: [Int] = []
        if it.nodeID == u.nodeID && it.vaultUUID == u.vaultUUID {
            for v in u.versions where it.versions[v.version]?.attestation == nil {
                it.versions[v.version]?.attestation = v.attestation
                stored.append(v.version)
            }
        } else if let i = it.placements.firstIndex(where: { $0.nodeID == u.nodeID && $0.vaultUUID == u.vaultUUID }) {
            for v in u.versions {
                guard it.placements[i].checks[v.version] == v.keyCheck else { throw Self.refused(.versionConflict, "check") }
                if it.placements[i].attestations[v.version] == nil {
                    it.placements[i].attestations[v.version] = v.attestation
                    stored.append(v.version)
                }
            }
        } else {
            throw Self.refused(.versionConflict, "another node or vault")
        }
        if !stored.isEmpty {
            writes += 1
            items[it.id] = it
        }
        return AttestationUpdateOutcome(itemID: it.id, onePasswordVaultID: it.vault, written: !stored.isEmpty,
                                        stored: stored, kept: [], storedVersions: [])
    }

    func reveal(onePasswordVaultID: String, itemID: String, versions: [Int]?) async throws -> RevealedKeys {
        try await reveal(onePasswordVaultID: onePasswordVaultID, itemID: itemID, versions: versions, placement: nil)
    }

    func reveal(onePasswordVaultID: String, itemID: String, versions: [Int]?, placement: PlacementRef?) async throws
        -> RevealedKeys
    {
        guard let it = items[itemID] else { throw Self.refused(.notFound, "not found") }
        let p = placement.flatMap { ref in it.placements.first { $0.nodeID == ref.nodeID && $0.vaultUUID == ref.vaultUUID } }
        if placement != nil, p == nil, !(placement?.nodeID == it.nodeID && placement?.vaultUUID == it.vaultUUID) {
            throw Self.refused(.notFound, "no record of that node")
        }
        let uuid = p?.vaultUUID ?? it.vaultUUID
        let wanted = versions ?? (p.map { Array($0.checks.keys) } ?? Array(it.versions.keys))
        let keys = try wanted.sorted(by: >).map { n -> KeyVersion in
            guard let v = it.versions[n], let check = p.map({ $0.checks[n] }) ?? v.check else {
                throw Self.refused(.notFound, "no version \(n)")
            }
            guard check == fakeCheck(vault: uuid, version: n, byte: v.byte) else { throw Self.refused(.keyCheckMismatch, "v\(n)") }
            return KeyVersion(version: n, key: SecretBytes(Data(repeating: v.byte, count: 32)), keyCheck: check,
                              needed: v.state != .retired, attestation: p.map { $0.attestations[n] } ?? v.attestation)
        }
        return RevealedKeys(itemID: it.id, onePasswordVaultID: it.vault, nodeID: p?.nodeID ?? it.nodeID,
                            vaultUUID: uuid, currentVersion: p?.current ?? it.current, versions: keys)
    }

    func reconcile(_ r: ReconcileRequest) async throws -> ReconcileOutcome {
        reconciles += 1
        guard var canon = items[r.itemID], let from = items[r.fromItemID] else { throw Self.refused(.notFound, "not found") }
        for (n, v) in from.versions where canon.versions[n].map({ $0.byte != v.byte }) ?? false {
            throw Self.refused(.versionConflict, "the two items hold different keys for version \(n)")
        }
        let old = canon.placements.first { $0.nodeID == from.nodeID && $0.vaultUUID == from.vaultUUID }
        for (n, v) in from.versions where old?.checks[n].map({ $0 != v.check }) ?? false {
            throw Self.refused(.versionConflict, "recorded under another check")
        }
        // Never a key into the core's item: an older item with versions it lacks stays a separate backup.
        let missing = from.versions.keys.filter { canon.versions[$0] == nil }.sorted(by: >)
        guard missing.isEmpty else {
            return ReconcileOutcome(itemID: canon.id, fromItemID: from.id, written: false, covered: false, missing: missing)
        }
        var p = old ?? Placement(nodeID: from.nodeID, nodeName: from.nodeName, vaultUUID: from.vaultUUID, current: 0,
                                 needed: [], checks: [:], attestations: [:])
        if from.current > p.current {
            p.current = from.current
            p.needed = from.versions.filter { $0.value.state != .retired }.map(\.key).sorted(by: >)
        }
        for (n, v) in from.versions {
            if p.checks[n] == nil { p.checks[n] = v.check }
            if p.attestations[n] == nil, let a = v.attestation { p.attestations[n] = a }
        }
        let before = Self.meta(canon)
        if let i = canon.placements.firstIndex(where: { $0.nodeID == from.nodeID && $0.vaultUUID == from.vaultUUID }) {
            canon.placements[i] = p
        } else {
            canon.placements.append(p)
        }
        let written = Self.meta(canon) != before
        if written {
            writes += 1
            items[canon.id] = canon
        }
        return ReconcileOutcome(itemID: canon.id, fromItemID: from.id, written: written, covered: true)
    }
}
