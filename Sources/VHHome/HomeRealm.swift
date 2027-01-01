public import Foundation
public import VHContract
public import VHCore
public import VHFlow
public import VHNodes

/// Home's map, from what the app holds: this Mac, its servers, their vaults and the buckets behind them, as a
/// ``FlowScene``, with the words of each one's card.
///
/// It draws what was reported and nothing else. A link moves only with a rate somebody measured: this Mac's own transfers
/// (``TransferStats``) and each bucket's running round (``SyncFeed``). Where there is a state but no rate (a mirror, a vault of
/// this Mac's, Finder's own transfers) the link stands still and the card says the state. An unreachable server's figures are
/// old, so nothing of it moves.
public struct HomeRealm: Sendable, Equatable {
    // MARK: Inputs

    /// One saved node, with what moves through it.
    public struct Server: Sendable {
        public var server: HomeDashboard.Server
        /// Its install id, by which other servers name it as a mirror's other end.
        public var serverNodeID: String?
        /// Bytes per second between this Mac and it, as this app's transfers measure them; nil while nothing moves.
        public var up: Double?
        public var down: Double?
        /// What its cloud vaults' sync is doing (``SyncFeed/vaults``).
        public var sync: [WsModel.SyncVaultProgress]
        public var clock: ServerClock
        public var mirrors: [MirroredVault]
        /// The vaults this account may open, for one that may not read the node's figures.
        public var accessible: [NodeDigest.Storage.VaultRef]
        public var offlineSince: Date?

        public init(_ server: HomeDashboard.Server, serverNodeID: String? = nil, up: Double? = nil, down: Double? = nil,
                    sync: [WsModel.SyncVaultProgress] = [], clock: ServerClock = ServerClock(), mirrors: [MirroredVault] = [],
                    accessible: [NodeDigest.Storage.VaultRef] = [], offlineSince: Date? = nil) {
            self.server = server
            self.serverNodeID = serverNodeID
            self.up = up
            self.down = down
            self.sync = sync
            self.clock = clock
            self.mirrors = mirrors
            self.accessible = accessible
            self.offlineSince = offlineSince
        }
    }

    // MARK: Outputs

    /// Everything, before the quiet vaults of a full server are folded (``FlowScene/condensed(vaultsPerHome:)``).
    public private(set) var whole = FlowScene()
    /// What the map draws.
    public private(set) var scene = FlowScene()
    public private(set) var cards: [FlowNode.ID: Card] = [:]
    /// What moves now or doesn't get on, for the list; trouble first, then the fastest.
    public private(set) var traffic: [Traffic] = []
    /// Links of reachable servers that stalled or failed: no server's health says it, so Home's sentence takes it from here.
    public private(set) var trouble: [HomeDashboard.Attention] = []

    public struct Card: Sendable, Hashable, Identifiable {
        public var id: FlowNode.ID
        public var kind: FlowNode.Kind
        public var name: String
        /// "Server", "Vault on Northstar".
        public var place: String
        public var status: String
        public var tone: HomeDashboard.Tone
        public var facts: [Fact]
        /// A sentence that says more, where there is one.
        public var note: String?
        public var target: Target?
        /// Its vaults and buckets can be looked at up close.
        public var opensUp: Bool
    }

    public struct Fact: Sendable, Hashable {
        public var term: String
        public var value: String
    }

    public struct Traffic: Sendable, Hashable, Identifiable {
        public var id: String
        public var from: String
        public var to: String
        public var words: String
        public var tone: HomeDashboard.Tone
        public var bytesPerSecond: Double
        public var target: Target?
    }

    /// Where opening one goes.
    public enum Target: Sendable, Hashable {
        case thisMacVaults
        case server(NodeID)
        case pair(NodeID)
        /// Its files.
        case vault(NodeID, Int64)
        /// The server's Vaults page (the folded ones).
        case vaults(NodeID)
        /// The server's Sync page: a bucket is what its vaults sync with.
        case sync(NodeID)
    }

    // MARK: Ids

    public static let mac: FlowNode.ID = "mac"
    public static func id(_ node: NodeID) -> FlowNode.ID { "node|\(node.rawValue)" }
    public static func id(_ node: NodeID, vault: Int64) -> FlowNode.ID { "vault|\(node.rawValue)|\(vault)" }
    public static func id(localVault uid: String) -> FlowNode.ID { "mac|\(uid)" }

    // MARK: Building

    public init(local: HomeDashboard.Local?, servers: [Server], now: Date = .now) {
        addMac(local)
        for server in servers { add(server, now: now) }
        addMirrors(servers)
        scene = whole.condensed()
        for node in scene.nodes where cards[node.id] == nil { cards[node.id] = foldedCard(node) }
        describeTraffic()
    }

    private mutating func addMac(_ local: HomeDashboard.Local?) {
        let held = local?.vaults ?? []
        let hasProblem = local?.problem != nil
        whole.nodes.append(FlowNode(id: Self.mac, name: "This Mac", detail: held.isEmpty ? nil : HomeDashboard.count(held.count, "vault"),
                                    kind: .thisMac, state: hasProblem ? .warning : .healthy))
        cards[Self.mac] = Card(id: Self.mac, kind: .thisMac, name: "This Mac", place: "Where you are",
                               status: hasProblem ? "Needs attention" : "Here", tone: hasProblem ? .warn : .ok,
                               facts: local == nil ? [] : [Fact(term: "Vaults held here", value: held.count.formatted())],
                               note: local?.problem, target: local == nil ? nil : .thisMacVaults, opensUp: !held.isEmpty)
        for vault in held {
            let id = Self.id(localVault: vault.uid), row = HomeDashboard.row(vault)
            let state: FlowNode.State = switch row.tone {
            case .danger: .error
            case .warn: .warning
            case .ok: .healthy
            case .info: vault.state == .opening ? .unknown : .healthy
            case .neutral: vault.shownInFinder ? .idle : .unknown
            }
            whole.nodes.append(FlowNode(id: id, name: vault.name, detail: row.status == HomeDashboard.upToDate ? nil : row.status,
                                        kind: .vault, state: state, home: Self.mac))
            let bucket = addLocalBucket(vault)
            whole.links.append(FlowLink(from: id, to: bucket, state: Self.localLink(vault), waiting: 0,
                                        note: row.needsAttention ? row.status : nil))
            cards[id] = Card(id: id, kind: .vault, name: vault.name, place: "Vault on this Mac", status: row.status, tone: row.tone,
                             facts: [Fact(term: "Stored in", value: row.storedIn), Fact(term: "Recovered by", value: row.recoveredBy)],
                             note: vault.sentence, target: .thisMacVaults, opensUp: false)
        }
    }

    private mutating func addLocalBucket(_ vault: HomeDashboard.LocalVault) -> FlowNode.ID {
        let isCloud = vault.storage == .managed
        let id = isCloud ? "bucket|cloud" : "bucket|mac|\(vault.bucket ?? vault.uid)"
        guard cards[id] == nil else { return id }
        let name = isCloud ? "Vaulthalla Cloud" : vault.bucket ?? "Your own storage"
        whole.nodes.append(FlowNode(id: id, name: name, detail: isCloud ? "Encrypted" : "Your own bucket", kind: .bucket, state: .idle))
        cards[id] = Card(id: id, kind: .bucket, name: name, place: isCloud ? "Managed storage" : "Your own storage account",
                         status: "Holds encrypted files", tone: .neutral, facts: [], target: .thisMacVaults, opensUp: false)
        return id
    }

    static func localLink(_ vault: HomeDashboard.LocalVault) -> FlowLink.State {
        switch vault.state {
        case .refusedRoot?, .keyMissing?, .needsOwnKey?: .failing
        case .paused?: vault.unpublished ? .stalled : .down
        case .opening?, .waitingForStorage?, .stopped?: .down
        // Finder's engine runs in its own process and the app isn't told its rate: the link is there, and stands still.
        case nil, .syncing?, .upToDate?, .needsUpdate?: .connected
        }
    }

    // MARK: A server

    /// How a server stands: the page header's art says the same.
    public static func state(of server: HomeDashboard.Server) -> FlowNode.State {
        switch server.member.reachability {
        case .notPaired, .connecting: return .unknown
        case .offline: return .offline
        case .revoked: return .error
        case .online: break
        }
        if server.needsPairingAgain { return .error }
        if server.incompatibility != nil { return .warning }
        switch server.member.digest.health {
        case .value(let health): return health.needsErrorAttention ? .error : health.needsWarningAttention ? .warning : .healthy
        // It is online, and that is all this account may know.
        case .denied, .unsupported: return .idle
        case .loading, .failed: return .unknown
        }
    }

    private mutating func add(_ facts: Server, now: Date) {
        let server = facts.server, member = server.member, id = Self.id(member.id), digest = member.digest
        let isOnline = member.reachability == .online && server.incompatibility == nil
        let state = Self.state(of: server), row = HomeDashboard.row(server)
        let words = Self.words(server, since: facts.offlineSince, now: now)
        let used = digest.storage.value.map { ByteSize.text($0.usedBytes) }
        whole.nodes.append(FlowNode(id: id, name: member.name, detail: state.isTrouble || state == .unknown ? words.short : used ?? words.short,
                                    kind: .server, state: state))
        let moves = isOnline ? [(FlowLink.Activity.uploading, facts.up), (.downloading, facts.down)]
            .compactMap { activity, rate in rate.flatMap { $0 > 0 ? FlowLink.Flow(activity, bytesPerSecond: $0) : nil } } : []
        whole.links.append(FlowLink(from: Self.mac, to: id, state: member.reachability == .online ? .connected : .down, flows: moves))

        let vaults = Self.vaults(facts)
        for vault in vaults { add(vault, of: facts, isOnline: isOnline, now: now) }

        var list: [Fact] = []
        if let count = row.vaultCount ?? (vaults.isEmpty ? nil : vaults.count) { list.append(Fact(term: "Vaults", value: count.formatted())) }
        if let used { list.append(Fact(term: "Stored", value: used)) }
        if let open = digest.conflicts.value { list.append(Fact(term: "Open conflicts", value: open == 0 ? "None" : open.formatted())) }
        for flow in moves { list.append(Fact(term: flow.activity == .uploading ? "From this Mac" : "To this Mac", value: ByteSize.rate(flow.bytesPerSecond))) }
        cards[id] = Card(id: id, kind: .server, name: member.name, place: "Server", status: words.long, tone: words.tone, facts: list,
                         note: isOnline || list.isEmpty ? words.note : "These figures are from when it was last reached.",
                         target: row.action == .pair ? .pair(member.id) : .server(member.id), opensUp: !vaults.isEmpty)
    }

    private static func words(_ server: HomeDashboard.Server, since: Date?, now: Date)
        -> (short: String, long: String, tone: HomeDashboard.Tone, note: String?) {
        switch server.member.reachability {
        case .notPaired: return ("Not paired yet", "Not paired yet", .neutral, "Pair this Mac with it to see its vaults.")
        case .connecting: return ("Connecting…", "Connecting…", .neutral, nil)
        case .revoked: return ("Pair again", "No longer accepts this Mac", .danger, "Pair again to manage it from here.")
        case .offline:
            guard let since else { return ("Offline", "Offline", .warn, nil) }
            let isToday = Calendar.current.isDate(since, inSameDayAs: now)
            let text = "Offline since " + (isToday ? since.formatted(date: .omitted, time: .shortened) : since.formatted(.dateTime.month(.abbreviated).day()))
            return (text, text, .warn, nil)
        case .online: break
        }
        if server.needsPairingAgain { return ("Pair again", "Needs pairing again", .danger, nil) }
        if let why = server.incompatibility { return ("Needs an update", "Needs an update", .warn, why) }
        switch server.member.digest.health {
        case .value(let health):
            let errors = health.unattendedErrorCount ?? health.errorCount, warnings = health.unattendedWarningCount ?? health.warningCount
            let counts = [errors > 0 ? HomeDashboard.count(Int(errors), "error") : nil,
                          warnings > 0 ? HomeDashboard.count(Int(warnings), "warning") : nil].compactMap { $0 }
            let first = health.alerts.first { !$0.isAttended && SeverityRank.of($0.severity) < 2 }?.title
            if health.needsErrorAttention { return (counts.first ?? "Errors", counts.isEmpty ? "Reports errors" : counts.joined(separator: " · "), .danger, first) }
            if health.needsWarningAttention { return (counts.last ?? "Warnings", counts.isEmpty ? "Reports warnings" : counts.joined(separator: " · "), .warn, first) }
            return ("Healthy", "Healthy", .ok, nil)
        case .denied, .unsupported: return ("Online", "Online", .neutral, "Its health isn't shared with this account.")
        case .loading: return ("Checking…", "Online, checking its health…", .neutral, nil)
        case .failed(let why): return ("Online", "Online", .neutral, why)
        }
    }

    /// The server's vaults, the largest first: those its figures list, else those this account may open, and any that its
    /// sync names besides.
    private static func vaults(_ facts: Server) -> [NodeDigest.Storage.VaultRef] {
        var out = facts.server.member.digest.storage.value?.vaults ?? facts.accessible
        let known = Set(out.map(\.id))
        out += facts.sync.filter { !known.contains($0.vaultID) }.map { .init(id: $0.vaultID, name: $0.vaultName) }
        return out.sorted { ($1.usedBytes ?? -1, $0.name, $0.id) < ($0.usedBytes ?? -1, $1.name, $1.id) }
    }

    private mutating func add(_ vault: NodeDigest.Storage.VaultRef, of facts: Server, isOnline: Bool, now: Date) {
        let member = facts.server.member, id = Self.id(member.id, vault: vault.id)
        let remotes = facts.sync.first { $0.vaultID == vault.id }?.remotes ?? []
        let name = vault.name.isEmpty ? "Vault \(vault.id)" : vault.name
        var worst = HomeDashboard.Tone.neutral, problem: String?, list: [Fact] = []
        if let used = vault.usedBytes { list.append(Fact(term: "Stored", value: ByteSize.text(used))) }

        for remote in remotes {
            let bucket = addBucket(remote, vault: id, of: member, isOnline: isOnline)
            let link = Self.link(remote, from: id, to: bucket, isOnline: isOnline, clock: facts.clock, now: now)
            whole.links.append(link)
            let title = remote.bucket ?? remote.name
            if link.state == .stalled || link.state == .failing {
                worst = min(worst, .warn)
                trouble.append(.init(id: "sync|\(link.id)", space: .servers, tone: .warn, subject: member.name,
                                     title: link.state == .stalled ? "\(name) has stalled" : "\(name) couldn't send everything",
                                     message: link.state == .stalled ? "Nothing reaches \(title). \(HomeDashboard.count(link.waiting, "file")) waiting."
                                         : "\(HomeDashboard.count(link.waiting, "file")) failed on the way to \(title). The next round tries again.",
                                     target: .sync(member.id)))
                problem = problem ?? "\(title): \(link.note ?? "needs attention")"
            }
            list.append(Fact(term: title, value: Self.words(link, remote)))
        }
        if remotes.isEmpty, let bucket = vault.bucket {
            // Named in the node's figures only: where the files go is known, not how the sync stands.
            let bucketID = "bucket|\(member.id.rawValue)||\(bucket)"
            if cards[bucketID] == nil { addBucketNode(bucketID, name: bucket, detail: "S3 bucket", state: isOnline ? .idle : .unknown, status: "In use", tone: .neutral, on: member) }
            whole.links.append(FlowLink(from: id, to: bucketID, state: isOnline ? .connected : .down))
            list.append(Fact(term: "Bucket", value: bucket))
        }

        let tone = vault.status.map(HomeDashboard.tone(severity:))
        let state: FlowNode.State, status: String
        if !isOnline {
            (state, status) = Self.state(of: facts.server) == .offline || member.reachability == .revoked ? (.offline, "Server not reachable") : (.unknown, "Not known yet")
        } else if tone == .danger {
            (state, status, worst) = (.error, "Storage error", .danger)
        } else if worst == .warn || tone == .warn {
            (state, status, worst) = (.warning, problem ?? "Storage needs a look", .warn)
        } else if !vault.isActive {
            (state, status) = (.idle, "Inactive")
        } else if tone == .ok || tone == .info {
            (state, status, worst) = (.healthy, "Healthy", .ok)
        } else {
            (state, status) = (.idle, "Available")
        }
        let size = vault.usedBytes.map { ByteSize.text($0) }
        whole.nodes.append(FlowNode(id: id, name: name, detail: state.isTrouble && state != .offline ? problem.map { _ in "Needs a look" } ?? status : size,
                                    kind: .vault, state: state, home: Self.id(member.id)))
        cards[id] = Card(id: id, kind: .vault, name: name, place: "Vault on \(member.name)", status: state == .warning && problem != nil ? "Needs a look" : status,
                         tone: worst, facts: list, note: problem, target: isOnline ? .vault(member.id, vault.id) : .server(member.id), opensUp: false)
    }

    // MARK: Buckets

    /// Providers whose bucket names are unique everywhere: two servers that name the same one use the same bucket.
    private static let worldwide: Set<String> = ["AWS", "Amazon S3", "Backblaze B2"]

    private mutating func addBucket(_ remote: SyncRemote, vault: FlowNode.ID, of member: FleetSummary.Member, isOnline: Bool) -> FlowNode.ID {
        let provider = remote.provider ?? ""
        let id = remote.bucket.map { "bucket|\(Self.worldwide.contains(provider) ? "" : member.id.rawValue)|\(provider)|\($0)" }
            ?? "bucket|\(vault)|\(remote.remoteID)"
        let limited = remote.access != SyncRemote.Access.full
        let state = BucketState(remote.state)
        let detail = limited ? (remote.access == SyncRemote.Access.readOnly ? "Read-only" : "Access is off") : state == .active ? remote.provider : state.label
        // Limited may be just what somebody chose: said, and not called a fault.
        let drawn: FlowNode.State = !isOnline ? .unknown : limited ? .idle : state == .active || state == .filling ? .healthy : .idle
        if cards[id] == nil {
            addBucketNode(id, name: remote.bucket ?? remote.name, detail: detail, state: drawn,
                          status: !isOnline ? "Not known now" : limited ? detail ?? "Limited" : state.label,
                          tone: !isOnline ? .neutral : limited ? .neutral : state == .active ? .ok : .info, on: member)
            if let provider = remote.provider { cards[id]?.facts.append(Fact(term: "Provider", value: provider)) }
            if let tier = remote.storageTier, !tier.isEmpty { cards[id]?.facts.append(Fact(term: "Storage class", value: BucketTier.title(tier, provider: remote.provider))) }
        } else if isOnline, let i = whole.nodes.firstIndex(where: { $0.id == id }), whole.nodes[i].state == .unknown {
            // Another server that can be reached knows it too.
            (whole.nodes[i].state, whole.nodes[i].detail) = (drawn, detail)
        }
        return id
    }

    private mutating func addBucketNode(_ id: FlowNode.ID, name: String, detail: String?, state: FlowNode.State, status: String, tone: HomeDashboard.Tone,
                                        on member: FleetSummary.Member) {
        whole.nodes.append(FlowNode(id: id, name: name, detail: detail, kind: .bucket, state: state))
        cards[id] = Card(id: id, kind: .bucket, name: name, place: "Bucket of \(member.name)", status: status, tone: tone, facts: [],
                         target: .sync(member.id), opensUp: false)
    }

    /// A bucket's link, as its rounds say: the same judgement as the menu bar's sync sign (``SyncSign``).
    static func link(_ remote: SyncRemote, from: FlowNode.ID, to: FlowNode.ID, isOnline: Bool, clock: ServerClock, now: Date) -> FlowLink {
        var link = FlowLink(id: "\(from)→\(to)#\(remote.remoteID)", from: from, to: to)
        guard isOnline else { link.state = .down; return link }
        if let failed = remote.failedRound {
            link.state = .failing
            link.waiting = Int(failed.failed.files)
            link.note = "\(HomeDashboard.count(link.waiting, "file")) failed"
        } else if let round = remote.round {
            if round.isStuck(clock: clock, now: now) {
                link.state = .stalled
                link.waiting = Int(round.waiting.files) + round.active.count + Int(round.activeHidden)
                link.note = "Stalled"
            } else if let rate = round.bytesPerSecond, rate > 0 {
                let ways = Set(round.active.map(\.direction))
                // One figure for the whole round: both ways, or a way this account isn't told, is drawn as sync.
                let activity: FlowLink.Activity = ways == [SyncMovingFile.Direction.up] ? .uploading
                    : ways == [SyncMovingFile.Direction.down] ? .downloading : .syncing
                link.flows = [.init(activity, bytesPerSecond: Double(rate))]
            }
        }
        return link
    }

    private static func words(_ link: FlowLink, _ remote: SyncRemote) -> String {
        switch link.state {
        case .down: return "Not known now"
        case .stalled, .failing: return link.note ?? ""
        case .connected: break
        }
        if let flow = link.flows.first {
            let rate = ByteSize.rate(flow.bytesPerSecond)
            let failed = remote.round?.failed.files ?? 0
            return [rate, remote.round?.percentText, failed > 0 ? "\(failed) failed" : nil].compactMap { $0 }.joined(separator: ", ")
        }
        if let round = remote.round { return round.stateText }
        return BucketState(remote.state) == .active ? "Nothing to send" : BucketState(remote.state).label
    }

    // MARK: Mirrors

    /// Two of this Mac's servers that mirror vaults with each other. No server reports a mirror's rate, so the link never
    /// moves; its state and the changes that wait are in the servers' cards.
    private mutating func addMirrors(_ servers: [Server]) {
        let byNodeID = Dictionary(servers.compactMap { s in s.serverNodeID.map { ($0, s) } }, uniquingKeysWith: { a, _ in a })
        struct Pair { var from: NodeID, to: NodeID, reporter: NodeID, rows: [Int64: MirroredVault] = [:], isUp = true }
        var pairs: [Set<NodeID>: Pair] = [:], order: [Set<NodeID>] = []
        for server in servers {
            let me = server.server.member
            for row in server.mirrors where row.hasMirrorRecord && row.link != .unlinked {
                guard let peer = row.peer.flatMap({ byNodeID[$0.nodeID] })?.server.member, peer.id != me.id else { continue }
                let key: Set = [me.id, peer.id]
                if pairs[key] == nil {
                    order.append(key)
                    pairs[key] = row.role == .core ? Pair(from: me.id, to: peer.id, reporter: me.id) : Pair(from: peer.id, to: me.id, reporter: me.id)
                }
                // Both ends may list the same mirror: what one of them says is enough.
                guard pairs[key]!.reporter == me.id else { continue }
                pairs[key]!.rows[row.vaultID] = row
                let bothThere = me.reachability == .online && peer.reachability == .online
                if row.link != .up || !bothThere { pairs[key]!.isUp = false }
            }
        }
        for key in order {
            let pair = pairs[key]!, rows = Array(pair.rows.values), from = Self.id(pair.from), to = Self.id(pair.to)
            let broken = rows.count { [.diverged, .expired, .stopped, .forked, .rejoining].contains($0.state) }
            let waiting = rows.reduce(0) { $0 + Int($1.pendingChanges) }
            whole.links.append(FlowLink(id: "mirror|\(from)|\(to)", from: from, to: to, state: !pair.isUp ? .down : broken > 0 ? .failing : .connected,
                                        waiting: waiting, note: broken > 0 ? "\(HomeDashboard.count(broken, "mirror")) stopped" : nil))
            if broken > 0 {
                let names = [cards[from]?.name, cards[to]?.name].compactMap { $0 }
                trouble.append(.init(id: "mirror|\(from)|\(to)", space: .servers, tone: .warn, subject: names.joined(separator: " and "),
                                     title: "\(HomeDashboard.count(broken, "mirrored vault")) stopped",
                                     message: "Changes wait until the mirror runs again.", target: .mirrors(pair.reporter)))
            }
            var text = HomeDashboard.count(rows.count, "vault")
            if broken > 0 { text += ", \(broken) stopped" } else if waiting > 0 { text += ", \(HomeDashboard.count(waiting, "change")) waiting" }
            for (one, other) in [(from, to), (to, from)] {
                let name = cards[other]?.name ?? ""
                cards[one]?.facts.append(Fact(term: "Mirrors with \(name)", value: text))
            }
        }
    }

    // MARK: The rest

    private func foldedCard(_ node: FlowNode) -> Card {
        let home = node.home.flatMap { cards[$0] }
        let target: Target? = switch home?.target {
        case .server(let id)?: .vaults(id)
        default: home?.target
        }
        return Card(id: node.id, kind: .vault, name: node.name, place: node.home == Self.mac ? "Vaults on this Mac" : "Vaults on \(home?.name ?? "the server")",
                    status: node.state == .offline ? "Server not reachable" : "Quiet", tone: .neutral, facts: [], note: nil, target: target, opensUp: false)
    }

    private mutating func describeTraffic() {
        traffic = whole.links.compactMap { link in
            guard let from = cards[link.from]?.name, let to = cards[link.to]?.name else { return nil }
            let isStopped = link.state == .stalled || link.state == .failing
            guard isStopped || link.bytesPerSecond > 0 else { return nil }
            let words = isStopped ? link.note ?? "Needs attention"
                : link.flows.map { "\($0.activity.title) \(ByteSize.rate($0.bytesPerSecond))" }.joined(separator: " · ")
            return Traffic(id: link.id, from: from, to: to, words: words, tone: isStopped ? .warn : .info, bytesPerSecond: link.bytesPerSecond,
                           target: cards[link.to]?.target)
        }.sorted { ($0.tone, -$0.bytesPerSecond, $0.id) < ($1.tone, -$1.bytesPerSecond, $1.id) }
    }

    /// Everything through one server now: more light in its page header.
    public func bytesPerSecond(through node: NodeID) -> Double {
        let id = Self.id(node), core = Set(whole.nodes.filter { $0.id == id || $0.home == id }.map(\.id))
        return whole.links.reduce(0) { $0 + (core.contains($1.from) || core.contains($1.to) ? $1.bytesPerSecond : 0) }
    }
}

extension FlowLink.Activity {
    var title: String {
        switch self {
        case .uploading: "Uploading"
        case .downloading: "Downloading"
        case .syncing: "Syncing"
        case .mirroring: "Mirroring"
        }
    }
}
