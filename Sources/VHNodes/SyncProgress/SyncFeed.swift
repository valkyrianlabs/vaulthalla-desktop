public import Foundation
public import Observation
public import VHContract
public import VHTransport

/// One `sync.progress.changed` event (the server's design/sync/progress.md): all there is to say about a vault's sync
/// rounds right now, so a missed event costs nothing. The last event for a vault the account lost says it ended.
public enum SyncProgressChange: Sendable {
    /// The unsolicited frame's command.
    public static let command = "sync.progress.changed"

    case vault(WsModel.SyncVaultProgress, serverNow: Int64)
    case ended(vaultID: Int64)

    /// The event in an unsolicited frame; nil for any other frame, or one this version can't read.
    public init?(_ message: UnsolicitedMessage) {
        guard message.command == Self.command, message.requestId == nil, let data = message.data else { return nil }
        if data["subscribed"]?.boolValue == false, let vaultID = data["vault_id"]?.integerValue {
            self = .ended(vaultID: vaultID)
            return
        }
        guard let now = data["now"]?.integerValue, let vault = data["vault"],
              let encoded = try? JSONEncoder().encode(vault),
              let decoded = try? JSONDecoder().decode(WsModel.SyncVaultProgress.self, from: encoded) else { return nil }
        self = .vault(decoded, serverNow: now)
    }
}

/// What the sync of a node's cloud vaults is doing, live: the Sync page, its sidebar badge and the menu bar panel read it.
///
/// On a node with the `sync.progress` capability the feed subscribes to every vault once per connection and keeps what
/// each event says. Nothing polls then. When the subscription is refused or unanswered, ``observe()`` (the page) polls
/// `sync.progress.get` instead. On an older node there is nothing to ask, and ``isSupported`` says so.
@MainActor
@Observable
public final class SyncFeed {
    @ObservationIgnored public let queries: NodeQueries
    /// How often the page asks while the node doesn't push.
    public nonisolated let pollInterval: Duration

    /// By vault id.
    public private(set) var vaults: [Int64: WsModel.SyncVaultProgress] = [:]
    public private(set) var clock = ServerClock()
    /// Whether anything was answered on this connection or an earlier one.
    public private(set) var hasAnswered = false
    public private(set) var error: WsError?
    public private(set) var isFollowing = false

    /// Counts connections, so an answer to a subscription sent on an earlier one is ignored.
    @ObservationIgnored private var connection = 0
    @ObservationIgnored private var subscribing: Task<Void, Never>?
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(queries: NodeQueries, pollInterval: Duration = .seconds(5), now: @escaping @Sendable () -> Date = { .now }) {
        self.queries = queries
        self.pollInterval = pollInterval
        self.now = now
    }

    public var isSupported: Bool { queries.supports(capability: .syncProgress) == .yes }

    // MARK: What is shown

    /// The vaults by name.
    public var ordered: [WsModel.SyncVaultProgress] {
        vaults.values.sorted { ($0.vaultName.localizedLowercase, $0.vaultID) < ($1.vaultName.localizedLowercase, $1.vaultID) }
    }

    /// One bucket of a vault with something to say.
    public struct Entry: Identifiable, Sendable {
        public var vaultID: Int64
        public var vaultName: String
        public var remote: SyncRemote
        public var round: SyncRound

        public struct ID: Hashable, Sendable { var vault: Int64, remote: Int64 }
        public var id: ID { ID(vault: vaultID, remote: remote.remoteID) }
    }

    /// The rounds that move something now, the largest first.
    public var running: [Entry] {
        entries { $0.round }.sorted { $0.round.total.bytes > $1.round.total.bytes }
    }

    /// Buckets whose last round left files behind that no round is taking up now.
    public var failed: [Entry] { entries { $0.failedRound } }

    private func entries(_ round: (SyncRemote) -> SyncRound?) -> [Entry] {
        ordered.flatMap { vault in
            vault.remotes.compactMap { remote in
                round(remote).map { Entry(vaultID: vault.vaultID, vaultName: vault.vaultName, remote: remote, round: $0) }
            }
        }
    }

    /// All running rounds as one figure, "62%"; nil when nothing runs.
    public var badge: String? {
        let rounds = running.map(\.round)
        guard !rounds.isEmpty else { return nil }
        let total = rounds.reduce(0) { $0 + $1.total.bytes }
        guard total > 0 else { return rounds[0].percentText }
        let moved = rounds.reduce(0) { $0 + $1.bytesMoved }
        return "\(Int(min(Double(moved) / Double(total), 0.99) * 100))%"
    }

    /// The sign for all of it; nil while nothing moves and nothing is left behind, and while the node can't be reached
    /// (what is on hand is old then). A running round is reported every few seconds, so a stuck one shows by itself.
    public var sign: SyncSign? {
        guard queries.isConnected else { return nil }
        let now = now()
        return SyncSign.of(vaults.values.flatMap(\.remotes).compactMap { $0.sign(clock: clock, now: now) })
    }

    /// How many buckets ask for a person, by Home's rule (`HomeRealm`): each that stalled, and each whose last round left
    /// files behind. 0 while the node can't be reached.
    public var troubled: Int {
        guard queries.isConnected else { return 0 }
        let now = now()
        return vaults.values.flatMap(\.remotes).filter { $0.needsAttention(clock: clock, now: now) }.count
    }

    // MARK: The connection

    /// The app reports the node's connection. Online: subscribe, once per connection. Offline: what is on hand stays, and
    /// the node's status says that it is old.
    public func connectionChanged(online: Bool) {
        connection += 1
        subscribing?.cancel()
        subscribing = nil
        if isFollowing { isFollowing = false }   // unchanged, it must not redraw the view that made this feed
        guard online, isSupported else { return }
        let current = connection
        subscribing = Task { await self.subscribe(on: current) }
    }

    /// The subscription under way, if any (tests await it).
    var pendingSubscription: Task<Void, Never>? { subscribing }

    private func subscribe(on current: Int) async {
        do {
            let answer = try await queries.transport.send(Ws.Sync.Progress.Subscribe.self, payload: .init())
            guard current == connection, !Task.isCancelled else { return }
            replace(answer.vaults, serverNow: answer.now)
            isFollowing = true
        } catch {
            guard current == connection, !Task.isCancelled else { return }
            self.error = error
        }
        subscribing = nil
    }

    /// An event the node pushed.
    public func changed(_ change: SyncProgressChange) {
        switch change {
        case .vault(let vault, let serverNow):
            clock = ServerClock(serverNow: serverNow, received: now())
            set(vault)
        case .ended(let vaultID): vaults[vaultID] = nil
        }
    }

    /// Asks the node now.
    public func refresh() async {
        guard isSupported else { return }
        let current = connection
        do {
            let answer = try await queries.transport.send(Ws.Sync.Progress.Get.self, payload: .init())
            guard current == connection else { return }
            replace(answer.vaults, serverNow: answer.now)
        } catch {
            guard current == connection else { return }
            self.error = error
        }
    }

    /// Keeps the figures fresh while the calling task runs (the page's `.task`): asks only while the node doesn't push.
    public func observe() async {
        while !Task.isCancelled {
            if !isFollowing, subscribing == nil, queries.isActive, queries.isConnected { await refresh() }
            do { try await queries.time.sleep(pollInterval) } catch { return }
        }
    }

    private func replace(_ all: [WsModel.SyncVaultProgress], serverNow: Int64) {
        clock = ServerClock(serverNow: serverNow, received: now())
        error = nil
        hasAnswered = true
        let named = Set(all.map(\.vaultID))
        for id in vaults.keys where !named.contains(id) { vaults[id] = nil }
        for vault in all { set(vault) }
    }

    /// A round that ended changed what its bucket holds and is a recorded run now: what is on screen of both is asked for again.
    private func set(_ vault: WsModel.SyncVaultProgress) {
        let before = vaults[vault.vaultID]?.remotes.compactMap { $0.round?.run } ?? []
        let after = Set(vault.remotes.compactMap { $0.round?.run })
        vaults[vault.vaultID] = vault
        if before.contains(where: { !after.contains($0) }) {
            queries.invalidate(prefix: "sync.parity")
            queries.invalidate(prefix: "stats.vault.sync")
        }
    }
}
