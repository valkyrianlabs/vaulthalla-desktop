public import VHContract
public import VHCore
public import VHNodes
public import VHOnePassword
public import VHTransport

/// Which placements on paired nodes are the same vault (desktop#175), decided only from what the nodes themselves
/// record, never from a name, a numeric vault id, a version number or a key check:
///
/// 1. **The vault's uid** (`vault.keys.status` `vault_uid`): the same on a vault and its mirror. A detached copy and an
///    opaque copy share it too, so it is never enough on its own.
/// 2. **Where each key version came from** (`needed_versions[].origin`): a mirror records, for every version its core
///    delivered over their link, the core's node id and vault id (anchor `peer`), proven against the core's attestation
///    key pinned at pairing. A mirror links to a core only when *every* version it needs came that way from exactly
///    that core vault; a version it minted itself (a detached copy after its re-key, a former core after a switch) or
///    recovered from a kit or export keeps it separate.
/// 3. **The mirror relationship, from both ends** (`mirror.list`): the mirror's node lists the vault as `mirror` of the
///    core's node, live or paused; the core's node lists its vault as `core` of the mirror's node, live or paused too.
///    A detached, orphaned, diverged, forked, expired or stopped copy is never linked.
///
/// The helper then compares the key bytes themselves before anything is recorded in the core's item
/// (`item.upsert` with `canonical`): a mirror is recorded there only for versions the core's item already holds with
/// the same bytes, and its other backups go to its own item, so even a wrong link could never store two keys under one
/// version or take a version number from the core. The export is checked against what the link was verified for too
/// (``KeyBackupSync``).
///
/// Anything short of that keeps the placements separate, each with its own item as before, and says why.
public enum VaultLineage {
    /// One node's vault, as the nodes report it.
    public struct Placement: Sendable {
        public let key: PlacementKey
        /// The node id written into 1Password for this node (``KeyBackupNode/backupID``).
        public let backupNodeID: String
        public let nodeName: String
        public let status: WsModel.VaultKeyStatus
        /// That node's `mirror.list`; nil when it wasn't asked (no other paired node shares the vault's uid).
        public let mirrors: MirrorMembership?

        public init(key: PlacementKey, backupNodeID: String, nodeName: String, status: WsModel.VaultKeyStatus,
                    mirrors: MirrorMembership?) {
            self.key = key
            self.backupNodeID = backupNodeID
            self.nodeName = nodeName
            self.status = status
            self.mirrors = mirrors
        }

        var vaultUid: String? {
            guard !status.deleted, case .value(let uid)? = status.vaultUid, !uid.isEmpty else { return nil }
            return uid
        }

        /// The node's own id, when it reported one and it is the id 1Password items name it by.
        var serverNodeID: String? {
            guard let id = status.nodeID, !id.isEmpty, id == backupNodeID else { return nil }
            return id
        }

        /// Every version the node needs: the current one and the older ones it lists.
        var versions: [Int64] {
            Array(Set([status.version] + status.neededVersions.map(\.version))).sorted(by: >)
        }

        func origin(_ version: Int64) -> WsModel.VaultKeyNeededVersion.Origin? {
            guard case .value(let origin)? = status.neededVersions.first(where: { $0.version == version })?.origin else {
                return nil
            }
            return origin
        }
    }

    /// The anchor a mirror records for a key version its core delivered over their link.
    public static let peerAnchor = "peer"
    /// Mirror states whose copy follows its core.
    public static let followingStates: Set<String> = ["live", "paused"]

    /// Every placement's link. Placements whose uid no other placement shares are `.alone`.
    public static func links(_ placements: [Placement]) -> [PlacementKey: PlacementLink] {
        var out: [PlacementKey: PlacementLink] = [:]
        let groups = Dictionary(grouping: placements.filter { $0.vaultUid != nil }, by: { $0.vaultUid! })
        for placement in placements { out[placement.key] = .alone }
        for group in groups.values where group.count > 1 {
            var mirrorsOf: [PlacementKey: [PlacementKey]] = [:]
            var reasons: [PlacementKey: String] = [:]
            for candidate in group {
                switch verify(candidate, in: group) {
                case .success(let core):
                    out[candidate.key] = .mirror(of: CanonicalPlacement(
                        key: core.key, backupNodeID: core.backupNodeID, nodeName: core.nodeName,
                        vaultName: core.status.vaultName))
                    mirrorsOf[core.key, default: []].append(candidate.key)
                case .failure(let why):
                    reasons[candidate.key] = why.words
                }
            }
            for placement in group {
                if case .mirror = out[placement.key] { continue }
                if let mirrors = mirrorsOf[placement.key] {
                    out[placement.key] = .canonical(mirrors: mirrors.sorted())
                } else {
                    out[placement.key] = .separate(reason: reasons[placement.key] ?? Unlinked.noRelationship.words)
                }
            }
        }
        return out
    }

    /// Why a placement isn't linked, in plain words.
    public enum Unlinked: Error, Equatable {
        case noNodeID(node: String)
        case membershipUnknown(node: String, why: String)
        case notAMirror(role: String, node: String)
        case notFollowing(state: String, core: String)
        case coreNotPaired
        case coreDisagrees(core: String)
        case originsMissing(node: String)
        case keysFromElsewhere(core: String)
        case noRelationship

        public var words: String {
            switch self {
            case .noNodeID(let node):
                "\(node) didn’t report its node id, so its copy can’t be matched to another node’s."
            case .membershipUnknown(let node, let why):
                "\(node) didn’t say whether this vault is a mirror (\(why))."
            case .notAMirror(let role, let node):
                switch role {
                case "detached": "A detached copy on \(node): it no longer follows the vault it came from."
                case "orphaned": "An orphaned copy on \(node): its core ended the mirror."
                case "starting": "The mirror on \(node) is still starting."
                default: "Another paired node holds a vault with the same id, but neither says it mirrors the other."
                }
            case .notFollowing(let state, let core):
                "The mirror of \(core) is \(state), so it may no longer hold the same keys."
            case .coreNotPaired:
                "It mirrors a vault on a node this Mac isn’t paired with."
            case .coreDisagrees(let core):
                "\(core) doesn’t list this copy as its mirror."
            case .originsMissing(let node):
                "\(node) doesn’t report where each of this vault’s keys came from. Update Vaulthalla there to back it up with its core."
            case .keysFromElsewhere(let core):
                "Not every key of this copy came from \(core) (it made or recovered some itself)."
            case .noRelationship:
                "Another paired node holds a vault with the same id, but neither says it mirrors the other."
            }
        }
    }

    /// The core `candidate` is a verified mirror of, or why not.
    static func verify(_ candidate: Placement, in group: [Placement]) -> Result<Placement, Unlinked> {
        guard let selfID = candidate.serverNodeID else { return .failure(.noNodeID(node: candidate.nodeName)) }
        guard let membership = candidate.mirrors else {
            return .failure(.membershipUnknown(node: candidate.nodeName, why: "not asked"))
        }
        if let why = membership.unavailable { return .failure(.membershipUnknown(node: candidate.nodeName, why: why)) }
        let rows = membership.rows.filter { $0.vaultID == candidate.key.vaultID }
        guard let row = rows.first(where: { $0.role == "mirror" }) else {
            return .failure(.notAMirror(role: rows.first?.role ?? "none", node: candidate.nodeName))
        }
        guard let coreID = row.peerNodeID else { return .failure(.coreNotPaired) }
        guard let core = group.first(where: { $0.serverNodeID == coreID && $0.key.nodeID != candidate.key.nodeID }) else {
            return .failure(.coreNotPaired)
        }
        guard let state = row.state, followingStates.contains(state) else {
            return .failure(.notFollowing(state: row.state ?? "not following", core: core.nodeName))
        }
        // The core's own node, asked separately, must list this vault as the core of this mirror's node, and that mirror
        // as live or paused on its side too.
        guard let coreMembership = core.mirrors else {
            return .failure(.membershipUnknown(node: core.nodeName, why: "not asked"))
        }
        if let why = coreMembership.unavailable { return .failure(.membershipUnknown(node: core.nodeName, why: why)) }
        guard let coreRow = coreMembership.rows.first(where: {
            $0.vaultID == core.key.vaultID && $0.role == "core" && $0.peerNodeID == selfID
        }) else { return .failure(.coreDisagrees(core: core.nodeName)) }
        guard let coreState = coreRow.state, followingStates.contains(coreState) else {
            return .failure(.notFollowing(state: coreRow.state ?? "not following", core: core.nodeName))
        }
        // Every key version the mirror needs was delivered by that core vault over their link.
        let origins = candidate.versions.map(candidate.origin)
        // None at all: a node that doesn't report origins (or a vault it made itself). Some: it made or recovered the rest.
        guard origins.contains(where: { $0 != nil }) else { return .failure(.originsMissing(node: candidate.nodeName)) }
        guard origins.allSatisfy({ $0 != nil }) else { return .failure(.keysFromElsewhere(core: core.nodeName)) }
        guard origins.allSatisfy({ $0!.anchor == peerAnchor && $0!.nodeID == coreID && $0!.vaultID == core.key.vaultID })
        else { return .failure(.keysFromElsewhere(core: core.nodeName)) }
        return .success(core)
    }
}

/// One node's vault, identified the way Desktop addresses it (this Mac's id for the node, the node's vault id).
public struct PlacementKey: Hashable, Sendable, Comparable {
    public let nodeID: NodeID
    public let vaultID: Int64

    public init(nodeID: NodeID, vaultID: Int64) {
        self.nodeID = nodeID
        self.vaultID = vaultID
    }

    public static func < (a: Self, b: Self) -> Bool {
        (a.nodeID.rawValue, a.vaultID) < (b.nodeID.rawValue, b.vaultID)
    }
}

/// The vault's core, as a mirror's backup names it.
public struct CanonicalPlacement: Hashable, Sendable {
    public let key: PlacementKey
    public let backupNodeID: String
    public let nodeName: String
    public let vaultName: String

    public init(key: PlacementKey, backupNodeID: String, nodeName: String, vaultName: String) {
        self.key = key
        self.backupNodeID = backupNodeID
        self.nodeName = nodeName
        self.vaultName = vaultName
    }

    /// The canonical identity the helper files the mirror's keys under.
    public var ref: PlacementRef {
        PlacementRef(nodeID: backupNodeID, nodeName: nodeName, vaultUUID: String(key.vaultID), vaultName: vaultName)
    }
}

/// How one placement's backup relates to the other placements of its vault.
public enum PlacementLink: Hashable, Sendable {
    /// No other paired node holds this vault: its own item, as always.
    case alone
    /// The vault's core: its item is the vault's one item, and records these verified mirrors too.
    case canonical(mirrors: [PlacementKey])
    /// A verified mirror of `of`: recorded in the core's item for keys that item holds; keys it lacks go to this node's
    /// own item until the core backs them up (only the core's own backups add keys to its item).
    case mirror(of: CanonicalPlacement)
    /// Another paired node holds a vault with the same uid, but it isn't verified to be this vault's mirror or core:
    /// kept separate, with its own item, for this reason.
    case separate(reason: String)

    public var core: CanonicalPlacement? {
        if case .mirror(let core) = self { return core }
        return nil
    }
}

/// A node's mirror relationships (`mirror.list`, super admins only), or why they aren't known.
public struct MirrorMembership: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public let vaultID: Int64
        /// core | mirror | orphaned | starting | detached, or a newer daemon's value.
        public let role: String
        /// The other server's node id (`peer.node_id`).
        public let peerNodeID: String?
        /// live | paused | diverged | ..., nil without a mirror row.
        public let state: String?

        public init(vaultID: Int64, role: String, peerNodeID: String?, state: String?) {
            self.vaultID = vaultID
            self.role = role
            self.peerNodeID = peerNodeID
            self.state = state
        }
    }

    public let rows: [Row]
    /// Why the node's relationships aren't known (not allowed, not supported, the request failed); nil when they are.
    public let unavailable: String?

    public init(rows: [Row]) {
        self.rows = rows
        unavailable = nil
    }

    public init(unavailable why: String) {
        rows = []
        unavailable = why
    }

    public init(_ response: Ws.Mirror.List.Response) {
        self.init(rows: response.vaults.map {
            Row(vaultID: $0.vaultID, role: $0.role, peerNodeID: $0.peer?.nodeID, state: $0.state)
        })
    }

    /// Asks `transport` (`mirror.list`). Never throws: a refusal is a membership that says why it is unknown.
    public static func fetch(_ transport: any NodeTransport) async -> MirrorMembership {
        if await transport.commandSupport(.mirrorList) == .no {
            return MirrorMembership(unavailable: "its Vaulthalla has no mirrors")
        }
        do throws(WsError) {
            return MirrorMembership(try await transport.send(Ws.Mirror.List.self, payload: WsNoPayload()))
        } catch {
            switch error {
            case .denied: return MirrorMembership(unavailable: "only a super admin there may see its mirrors")
            case .disconnected: return MirrorMembership(unavailable: "not connected")
            default:
                return MirrorMembership(unavailable: error.isUnknownCommand ? "its Vaulthalla has no mirrors" : error.message)
            }
        }
    }
}
