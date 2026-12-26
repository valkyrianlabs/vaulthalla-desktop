import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
import VHIdentity
@testable import VHNodes
import VHTransport

/// A real sync round followed by push (`sync.progress`, 1.44 or later; the server's design/sync/progress.md;
/// design/interop-testing.md): this Mac pairs as the instance's super admin, a new vault sends one large file and a few
/// small ones to a slow bucket that drops one part's connection, and Desktop's own `SyncFeed` says how far it is, without
/// asking once. Skipped unless `VH_LIVE_NODE` and `VH_LIVE_SLOW_S3` are set: the latter is the endpoint and bucket that
/// the server repository's `python3 -m vhh.drill_sync serve` prints, as the daemon reaches it. Never a real provider.
@Suite(.enabled(if: LiveNode.isConfigured && LiveNode.slowStorage != nil,
                "set VH_LIVE_NODE=<host:port> and VH_LIVE_SLOW_S3=<endpoint>/<bucket> to run against a live daemon"),
       .serialized, .timeLimit(.minutes(5)))
struct LiveSyncProgressTests {
    /// What the feed said, each time it changed.
    private struct Seen: Sendable {
        var percent: String?
        var largeFile: Double?
        var retry: String?
        var timeLeft: String?
        var files: String
    }

    @Test func followsARoundByPushAndSeesTheCopyFillUp() async throws {
        let endpoint = try LiveNode.requireEndpoint()
        let bucket = try #require(LiveNode.slowStorage)
        try await LiveKeychain.withKeys { keys in
            let paired = try await LiveLink.pair(keys, tag: "live-sync", name: "sync", endpoint: endpoint,
                                                 run: LiveNode.runDirectory)
            let session = NodeSession(node: paired.node, keys: keys, configuration: .init())
            let events = Recorder(session.events)
            await session.start()
            try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil,
                         "the session never came online: \(events.all)")
            #expect(await session.supports(capability: .syncProgress) == .yes)

            let run = String(UUID().uuidString.prefix(6)).lowercased()
            let added = try await session.send(Ws.Storage.ApiKey.Add.self, payload: .init(
                name: "Slow bucket \(run)", provider: .other, accessKey: .value("testing"),
                secretAccessKey: .value("testing"), endpoint: .value(bucket.endpoint), region: "us-east-1"))
            let (vault, remote) = try await Self.makeVault("reels-\(run)", key: added.apiKey.name, bucket: bucket.name)

            let counting = CountingTransport(session)
            let negotiated = await session.nodeProtocol
            let feed = await MainActor.run {
                let queries = NodeQueries(transport: counting)
                queries.protocolChanged(negotiated)
                return SyncFeed(queries: queries)
            }
            let seen = Mutex<[Seen]>([])
            let forwarding = Task { await Self.forward(events, to: feed, vault: vault, seen: seen) }
            await MainActor.run { feed.connectionChanged(online: true) }
            try await LiveHealthPushTests.waitFor { await MainActor.run { feed.isFollowing } }
            #expect(await MainActor.run { feed.vaults[vault] != nil && feed.badge == nil })

            // 1. The round starts: it is on screen by itself.
            try await LiveNode.vh(["vault", "remote", "set", "\(vault)", remote, "--resume"], admin: true)
            try await LiveNode.vh(["vault", "sync", "\(vault)"], admin: true)
            try await LiveHealthPushTests.waitFor { await MainActor.run { feed.running.contains { $0.vaultID == vault } } }

            // 2. Meanwhile the copy is incomplete, and says why.
            try await LiveHealthPushTests.waitFor { seen.withLock { $0.contains { ($0.largeFile ?? 0) > 0.1 } } }
            let during = try #require(try await session.send(Ws.Sync.Parity.Get.self, payload: .init(vaultID: vault)).remotes.first)
            #expect(!during.isComplete && during.fraction < 1)
            #expect(!during.missing.isEmpty)

            // 3. It ends, and the copy is complete by the provider's checksums.
            try await LiveHealthPushTests.waitFor(within: .seconds(120)) {
                await MainActor.run { !feed.running.contains { $0.vaultID == vault } }
            }
            let after = try #require(try await session.send(Ws.Sync.Parity.Get.self, payload: .init(vaultID: vault)).remotes.first)
            #expect(after.isComplete && after.all.files == 5 && after.proof.checksum.files == 5, "\(after)")
            #expect(after.lastSuccessAt != nil && after.confirmedFraction == 1)
            #expect(await MainActor.run { feed.badge == nil && !feed.failed.contains { $0.vaultID == vault } })

            let all = seen.withLock { $0 }
            for row in all { print("[live] \(row.percent ?? "-") \(row.files) \(row.timeLeft ?? "") \(row.retry ?? "")") }
            #expect(Set(all.compactMap(\.largeFile)).filter { $0 > 0 && $0 < 1 }.count >= 6, "the large file moved in one jump")
            #expect(Set(all.compactMap(\.percent)).count >= 6)
            #expect(all.contains { $0.retry?.hasPrefix("The connection dropped at part 3 of") == true },
                    "the dropped connection was never shown")
            #expect(counting.count(of: "sync.progress.subscribe") == 1)
            #expect(counting.count(of: "sync.progress.get") == 0, "it asked although the node pushes")

            forwarding.cancel()
            await session.stop()
            try await LiveNode.vh(["device", "revoke", paired.deviceID], admin: true)
        }
    }

    /// A vault whose bucket is paused while its files are written, so that one round takes them all.
    private static func makeVault(_ name: String, key: String, bucket: String) async throws -> (Int64, String) {
        let vh = "\(LiveNode.runDirectory)/vh-admin"
        try await LiveNode.vh(["vault", "create", name, "--s3", "--api-key", key, "--bucket", bucket], admin: true)
        let listed = try await LiveNode.vhJSON(["vault", "list"], admin: true)
        let rows = listed.arrayValue ?? listed["vaults"]?.arrayValue ?? []
        let id = try #require(rows.first { $0["name"]?.stringValue == name }?["id"]?.integerValue, "\(listed)")
        try await LiveNode.vh(["vault", "sync", "set", "\(id)", "--sync-strategy", "sync", "--s3-budget-preset", "unlimited"],
                              admin: true)
        let remotes = try await LiveNode.vhJSON(["vault", "remote", "list", "\(id)"], admin: true)
        let remote = try #require(remotes["remotes"]?.arrayValue?.first?["name"]?.stringValue, "\(remotes)")
        try await LiveNode.vh(["vault", "remote", "set", "\(id)", remote, "--pause"], admin: true)
        for file in 1...4 {
            _ = try await LiveNode.remote(["sh", "-c", "head -c 700000 /dev/urandom | \(vh) fs put \(id) - /clip-\(file).mov"])
        }
        _ = try await LiveNode.remote(["sh", "-c", "head -c 120000000 /dev/urandom | \(vh) fs put \(id) - '/the long one.mov'"])
        return (id, remote)
    }

    /// Hands the session's `sync.progress.changed` events to the feed, as the app does, and notes what it then says.
    private static func forward(_ events: Recorder<NodeSession.Event>, to feed: SyncFeed, vault: Int64,
                                seen: borrowing Mutex<[Seen]>) async {
        var next = 0
        while !Task.isCancelled {
            let all = events.all
            for event in all.dropFirst(next) {
                guard case .syncProgress(let change) = event else { continue }
                let row = await MainActor.run { () -> Seen? in
                    feed.changed(change)
                    guard let round = feed.running.first(where: { $0.vaultID == vault })?.round else { return nil }
                    let large = round.active.first { $0.name == "the long one.mov" }
                    return Seen(percent: feed.badge, largeFile: large?.fraction,
                                retry: large?.retryText(clock: feed.clock, now: .now), timeLeft: round.timeLeftText,
                                files: round.filesText)
                }
                if let row { seen.withLock { $0.append(row) } }
            }
            next = all.count
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}
