import Foundation
import Synchronization
import Testing
import VHContract
import VHCore
import VHIdentity
import VHNodes
import VHTransport

/// Desktop-brokered server linking (the server's design/peers/link.md) against two live daemons, 1.27.0 or newer
/// (design/interop-testing.md, "Linked servers"): this Mac pairs with both as their super
/// admin, then ``ServerLinking`` links them through this Mac's real Device sessions, both ways round, and unlinks them.
/// Skipped unless `VH_LIVE_LINK_A` and `VH_LIVE_LINK_B` are set.
@Suite(.enabled(if: LiveLink.isConfigured, "set VH_LIVE_LINK_A and VH_LIVE_LINK_B=<host:port> to run"),
       .serialized, .timeLimit(.minutes(10)))
struct LiveServerLinkTests {
    @Test func linksTwoServersBothWaysAndUnlinksThem() async throws {
        let (endpointA, endpointB) = try LiveLink.requireEndpoints()
        try await LiveKeychain.withKeys { keys in
            let a = try await LiveLink.pair(keys, tag: "live-link-a", name: "link-a", endpoint: endpointA,
                                            run: LiveLink.runA)
            let b = try await LiveLink.pair(keys, tag: "live-link-b", name: "link-b", endpoint: endpointB,
                                            run: LiveLink.runB)
            var sessions: [NodeSession] = []
            defer {
                let stopping = sessions
                Task { for session in stopping { await session.stop() } }
            }
            for node in [a.node, b.node] {
                var settings = NodeSession.Configuration()
                settings.reconnect = ReconnectPolicy(base: .milliseconds(200), cap: .seconds(2))
                let session = NodeSession(node: node, keys: keys, configuration: settings)
                let events = Recorder(session.events)
                await session.start()
                try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil,
                             "\(node.displayName) never came online: \(events.all)")
                sessions.append(session)
            }
            let sideA = ServerLinking.Side(node: a.node, transport: sessions[0])
            let sideB = ServerLinking.Side(node: b.node, transport: sessions[1])

            // Both report the feature on, and nothing linked yet.
            #expect(await LinkedServers.availability(on: sessions[0], name: "link-a") == .on([]))
            #expect(await LinkedServers.availability(on: sessions[1], name: "link-b") == .on([]))

            // 1. A dials B (equal reachability: the first dials), with one confirmation and no code shown.
            let steps = StepLog()
            let first = await ServerLinking().link(sideA, sideB) { steps.add($0) }
            let linked = try first.get()
            #expect(linked.dialler == a.node.id && linked.acceptor == b.node.id)
            print("[live] linked: \(steps.all)")
            try await LiveLink.expectLinked(dialler: a, acceptor: b)

            // Desktop's own view: each side lists the other, connected, with its health.
            let rowsA = await LinkedServers.availability(on: sessions[0], name: "link-a").links
            let rowA = try #require(rowsA.first { $0.serverSPKISHA256 == b.node.serverPin })
            #expect(rowA.comparedBy == "desktop")
            print("[live] link-a sees \(rowA.name): connected \(rowA.health.connected), dialled by "
                + "\(String(describing: rowA.health.dialedBy)), rtt \(String(describing: rowA.health.roundTrip))")

            // Linking again is refused before anything is opened.
            #expect(await ServerLinking().link(sideA, sideB) == .failure(.alreadyLinked("link-a", "link-b")))

            // 2. Rename on one side only, then unlink from A: B is told and revokes its side too.
            try await LinkedServers.rename(rowA.id, to: "Linked B", on: sessions[0])
            #expect(try await LiveLink.live(on: LiveLink.runA).first?["name"]?.stringValue == "Linked B")
            try await LinkedServers.unlink(rowA.id, on: sessions[0])
            try await LiveLink.waitUntilUnlinked()
            print("[live] unlinked through Desktop; both sides revoked")

            // 3. The other way round: B dials A.
            var bFirst = sideB.node
            bFirst.endpoints = []
            var aMoreReachable = sideA.node
            aMoreReachable.endpoints = [AdvertisedEndpoint(host: endpointA.host, port: endpointA.port, kind: .wan)]
            let second = try await ServerLinking().link(ServerLinking.Side(node: aMoreReachable, transport: sessions[0]),
                                                        ServerLinking.Side(node: bFirst, transport: sessions[1])).get()
            #expect(second.dialler == b.node.id && second.acceptor == a.node.id)
            try await LiveLink.expectLinked(dialler: b, acceptor: a)
            let rowB = try #require(await LinkedServers.availability(on: sessions[1], name: "link-b").links.first)
            try await LinkedServers.unlink(rowB.id, on: sessions[1])
            try await LiveLink.waitUntilUnlinked()
            print("[live] linked the other way round and unlinked again")

            // Nothing left: no window, no request.
            for run in [LiveLink.runA, LiveLink.runB] {
                let pending = try await LiveLink.vhJSON(["peer", "pending"], run: run)
                #expect(pending["requests"]?.arrayValue?.isEmpty ?? true)
                #expect(pending["window"] == nil || pending["window"] == .null)
            }

            for session in sessions { await session.stop() }
            sessions = []
            for paired in [a, b] {
                try await LiveLink.vh(["device", "revoke", paired.deviceID], run: paired.run)
            }
        }
    }

    /// A Proxy Mirror from this Mac's side: ticked while linking, a link that opens at the other server, its quota, that link
    /// ended by the other server's admin, and moved home. B needs a public address and a quota below 1 TB
    /// (design/interop-testing.md, "Linked servers").
    @Test func sharesThroughTheOtherServer() async throws {
        let (endpointA, endpointB) = try LiveLink.requireEndpoints()
        try await LiveKeychain.withKeys { keys in
            let a = try await LiveLink.pair(keys, tag: "live-proxy-a", name: "link-a", endpoint: endpointA, run: LiveLink.runA)
            let b = try await LiveLink.pair(keys, tag: "live-proxy-b", name: "link-b", endpoint: endpointB, run: LiveLink.runB)
            let home = try await LiveLink.online(a, keys: keys), front = try await LiveLink.online(b, keys: keys)
            defer { Task { await home.stop(); await front.stop() } }

            // A tick on both, as one is for a Mac that is super admin on both: A allows, B serves.
            _ = try await ServerLinking().link(
                .init(node: a.node, transport: home, proxy: .init(allow: true)),
                .init(node: b.node, transport: front, proxy: .init(serve: true))).get()
            try await LiveLink.expectLinked(dialler: a, acceptor: b)
            let row = try await LiveLink.wait("A may share through B") {
                await LinkedServers.availability(on: home, name: "link-a").links.first { $0.proxy?.isOn(.allow) == true }
            }
            let back = try #require(await LinkedServers.availability(on: front, name: "link-b").links.first)
            #expect(back.proxy?.isOn(.serve) == true && back.proxy?.isOn(.allow) == false)
            #expect(row.proxy?.asks == [] && back.proxy?.asks == [])
            try await LinkedServers.setProxySpeed(row.id, to: 20_000_000, on: home)

            // The form: B's address is on the list and can be picked.
            let vault = try #require(try await home.send(Ws.Storage.Vault.List.self, payload: .init()).vaults
                .first { $0.name == "interop-vault" })
            let folder = try await home.send(Ws.Fs.Dir.List.self, payload: .init(vaultID: vault.id, path: "/"))
            let file = try #require(folder.files.first { $0.name == "hello.txt" })
            func places(_ current: WsModel.ShareThrough? = nil) async throws -> ShareLinkPlaces {
                ShareLinkPlaces(try await home.send(Ws.Share.Through.Options.self, payload: .init(vaultID: .value(vault.id))),
                                nodeName: "link-a", current: current)
            }
            let there = try #require(try await places().servers.first { $0.serverID == b.node.serverNodeID }?.places.first)
            #expect(try await places().isOpen(there))
            #expect(there.address?.hasPrefix("https://") == true)

            // Its quota, asked through A.
            let quota = try await home.send(Ws.Share.Through.Room.self, payload: .init(nodeID: try #require(there.serverID))).quota
            #expect(ShareQuotaText.warning(bytes: 44, quota: quota, server: "link-b") == nil)
            #expect(ShareQuotaText.warning(bytes: 1_000_000_000_000, quota: quota, server: "link-b") != nil)

            // Each kind of link gets B's address.
            let abilities = ShareLinkDraft.Abilities(await home.nodeProtocol)
            #expect(abilities.addresses && abilities.downloads)
            let hello = ShareLinkDraft.Item(vaultID: vault.id, entryID: Int64(file.id), path: "/hello.txt", name: "hello.txt",
                                            isDirectory: false, size: 44)
            var made: [Ws.Share.Link.Create.Response] = []
            for gives in [ShareGives.download, .access] {
                var draft = ShareLinkDraft(for: hello, starting: there, expires: .now + 3600)
                draft.gives = gives
                draft.label = "live \(gives.rawValue)"
                made.append(try await home.send(Ws.Share.Link.Create.self, payload: draft.creating(hello, roles: nil, on: abilities)))
            }
            for one in made {
                #expect(one.origin == there.address)
                #expect(one.share.through?.nodeID == there.serverID && one.share.through?.problem == nil)
            }
            func listed(_ id: String) async throws -> WsModel.ShareLink? {
                try await home.send(Ws.Share.Link.List.self, payload: .init(vaultID: .value(vault.id))).shares.first { $0.id == id }
            }

            // Somebody comes to B with the first one and gets A's file.
            let ended = made[0].share.id, path = try #require(made[0].urlPath)
            #expect(try await LiveLink.visit(path, run: LiveLink.runB) == "200 Hello from the Vaulthalla interop instance.\n")

            // B's admin ends it there. A hears of it, offers no address of B for it, and the other goes on.
            try await LiveLink.vh(["peer", "proxy-mirror", String(back.id), "--stop", ended], run: LiveLink.runB)
            let stopped = try await LiveLink.wait("A knowing that the link was ended") {
                try await listed(ended).flatMap { $0.through?.problem == WsModel.ShareThrough.Problem.stopped ? $0 : nil }
            }
            #expect(stopped.through?.message?.isEmpty == false)
            #expect(try await !LiveLink.visit(path, run: LiveLink.runB).hasPrefix("200"))
            #expect(try await places(stopped.through).server(of: there)?.unavailable != nil)
            #expect(try await listed(made[1].share.id)?.through?.problem == nil)

            // Moved home it is a new link.
            var moving = ShareLinkDraft(changing: stopped)
            moving.place = .init()
            #expect(moving.moves)
            let moved = try await home.send(Ws.Share.Link.Update.self,
                                            payload: try #require(moving.changing(roles: nil, on: abilities)))
            #expect(moved.publicToken != nil && moved.publicToken != made[0].publicToken)
            #expect(moved.share.through?.nodeID == nil && moved.share.through?.problem == nil)
            #expect(try await LiveLink.visit(try #require(moved.urlPath), run: LiveLink.runA).hasPrefix("200 Hello"))

            // Switched off by A: B's address can't be picked any more, and what is left there says so.
            try await LinkedServers.setProxy(row.id, .allow, to: false, on: home)
            _ = try await LiveLink.wait("the address gone from the form") { try await !places().isOpen(there) ? true : nil }
            #expect(try await listed(made[1].share.id)?.through?.problem != nil)
            print("[live] shared through link-b: ticked, linked, quota, ended there, moved home, switched off")

            try await LinkedServers.unlink(row.id, on: home)
            try await LiveLink.waitUntilUnlinked()
            await home.stop()
            await front.stop()
            for paired in [a, b] { try await LiveLink.vh(["device", "revoke", paired.deviceID], run: paired.run) }
        }
    }
}

final class StepLog: Sendable {
    private let steps = Mutex<[ServerLinking.Step]>([])
    func add(_ step: ServerLinking.Step) { steps.withLock { $0.append(step) } }
    var all: [ServerLinking.Step] { steps.withLock { $0 } }
}

/// The two instances: `vh-instance.sh` run dirs on the box (`VH_LIVE_LINK_RUN_A`, `_B`), their device listeners as this
/// Mac reaches them (`VH_LIVE_LINK_A`, `_B`).
enum LiveLink {
    private static let environment = ProcessInfo.processInfo.environment
    static let endpointA = environment["VH_LIVE_LINK_A"].flatMap(NodeEndpoint.init(parsing:))
    static let endpointB = environment["VH_LIVE_LINK_B"].flatMap(NodeEndpoint.init(parsing:))
    static let runA = environment["VH_LIVE_LINK_RUN_A"] ?? "/tmp/vhi_link_a"
    static let runB = environment["VH_LIVE_LINK_RUN_B"] ?? "/tmp/vhi_link_b"
    static var isConfigured: Bool { endpointA != nil && endpointB != nil }

    static func requireEndpoints() throws -> (NodeEndpoint, NodeEndpoint) {
        guard let endpointA, let endpointB else { throw LiveFailure("VH_LIVE_LINK_A/B are not set") }
        return (endpointA, endpointB)
    }

    struct Paired {
        var node: Node
        var deviceID: String
        var run: String
    }

    @discardableResult
    static func vh(_ arguments: [String], run: String) async throws -> String {
        try await LiveNode.remote(["\(run)/vh-admin"] + arguments)
    }

    static func vhJSON(_ arguments: [String], run: String) async throws -> JSONValue {
        let text = try await vh(arguments + ["--json"], run: run)
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// Pairs this Mac's test key with the instance as its super admin (`vh-admin`: the window is theirs, so the device
    /// acts as them), comparing the code through `vh` as ``LocalPairing`` does; with `approvalKey`, the node takes this
    /// Mac's approvals too.
    static func pair(_ keys: DeviceKeys, tag: String, name: String, endpoint: NodeEndpoint, run: String,
                     approvalKey: (any ApprovalSigner)? = nil) async throws -> Paired
    {
        let admin = LocalPairing { arguments in
            do {
                return .init(status: 0, stdout: try await vh(arguments, run: run))
            } catch {
                return .init(status: 1, stdout: "", stderr: String(describing: error))
            }
        }
        let identity = try await keys.identityForPairing(nodeTag: tag, deviceName: "Link Test Mac",
                                                         replacingExisting: true)
        try await admin.openWindow()
        var configuration = PairingClient.Configuration(endpoint: endpoint, deviceName: "Link Test Mac",
                                                        appVersion: "0.0.0-interop")
        configuration.approvalKeySPKI = approvalKey?.publicKeySPKI
        let client = PairingClient(identity: identity, configuration: configuration)
        let states = Recorder(client.start())
        defer { client.cancel() }
        let waiting = await states.first(within: .seconds(30)) { if case .awaitingApproval = $0 { true } else { false } }
        guard case .awaitingApproval(let code) = waiting else { throw LiveFailure("no code shown: \(states.all)") }
        try await admin.approve(deviceID: identity.deviceID, code: code.digits)
        let final = await states.first(within: .seconds(30)) { $0.isFinal }
        await admin.closeWindow()
        guard case .approved(let serverNodeID, _, let deviceID, let serverSPKI) = final else {
            throw LiveFailure("pairing with \(name) ended \(String(describing: final))")
        }
        print("[live] paired with \(name) as its super admin")
        let node = Node(id: NodeID(rawValue: tag), displayName: name, endpoint: endpoint,
                        pairing: .paired(serverSPKISHA256: serverSPKI, deviceID: deviceID, since: .now),
                        isNamedByUser: true, serverNodeID: serverNodeID)
        return Paired(node: node, deviceID: deviceID, run: run)
    }

    /// This Mac's session with a server it paired with, online.
    static func online(_ paired: Paired, keys: DeviceKeys) async throws -> NodeSession {
        var settings = NodeSession.Configuration()
        settings.reconnect = ReconnectPolicy(base: .milliseconds(200), cap: .seconds(2))
        let session = NodeSession(node: paired.node, keys: keys, configuration: settings)
        let events = Recorder(session.events)
        await session.start()
        try #require(await events.first(within: .seconds(20)) { $0.status == .online } != nil,
                     "\(paired.node.displayName) never came online: \(events.all)")
        return session
    }

    /// What a visitor of the server at `run` gets for `path`: the status, a space, the text.
    static func visit(_ path: String, run: String) async throws -> String {
        let config = try await LiveNode.remote(["grep", "^http_preview_server", "\(run)/config.yaml"])
        let port = try #require(config.firstMatch(of: /port: (\d+)/)?.1)
        let answer = try await LiveNode.remote(["curl", "-sS", "-m", "20", "-w", "\n%{http_code}", "http://127.0.0.1:\(port)\(path)"])
        let end = try #require(answer.trimmingCharacters(in: .newlines).lastIndex(of: "\n"))
        return answer[answer.index(after: end)...].trimmingCharacters(in: .newlines) + " " + answer[..<end]
    }

    /// Asks until there is an answer, for half a minute.
    static func wait<T>(_ what: String, _ ask: () async throws -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if let answer = try await ask() { return answer }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw LiveFailure("\(what): not within half a minute")
    }

    /// The live rows `vh peer list` reports.
    static func live(on run: String) async throws -> [JSONValue] {
        let list = try await vhJSON(["peer", "list"], run: run)
        return (list["peers"]?.arrayValue ?? []).filter { $0["revoked"] != true }
    }

    /// `vh peer list` on both: one live row each for the other's key, compared by Desktop, connected.
    static func expectLinked(dialler: Paired, acceptor: Paired) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        var last: (JSONValue?, JSONValue?) = (nil, nil)
        while ContinuousClock.now < deadline {
            let rowD = try await live(on: dialler.run).first {
                $0["spki_sha256"]?.stringValue == acceptor.node.serverPin?.hex
            }
            let rowA = try await live(on: acceptor.run).first {
                $0["spki_sha256"]?.stringValue == dialler.node.serverPin?.hex
            }
            last = (rowD, rowA)
            if rowD?["health"]?["connected"] == true, rowA?["health"]?["connected"] == true {
                #expect(rowD?["compared_by"] == "desktop" && rowA?["compared_by"] == "desktop")
                #expect(rowD?["node_id"]?.stringValue == acceptor.node.serverNodeID)
                #expect(rowA?["node_id"]?.stringValue == dialler.node.serverNodeID)
                print("[live] vh peer list: \(dialler.node.displayName) -> \(rowD?["name"]?.stringValue ?? "?") "
                    + "connected, compared_by desktop, dialed_by \(rowD?["health"]?["dialed_by"]?.stringValue ?? "?"); "
                    + "\(acceptor.node.displayName) -> \(rowA?["name"]?.stringValue ?? "?") connected, "
                    + "rtt \(rowA?["health"]?["rtt_ms"]?.integerValue.map(String.init) ?? "?") ms")
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw LiveFailure("the link never came up on both: \(String(describing: last))")
    }

    static func waitUntilUnlinked() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if try await live(on: runA).isEmpty, try await live(on: runB).isEmpty { return }
            try await Task.sleep(for: .seconds(1))
        }
        throw LiveFailure("still linked: \(try await live(on: runA)) / \(try await live(on: runB))")
    }
}
