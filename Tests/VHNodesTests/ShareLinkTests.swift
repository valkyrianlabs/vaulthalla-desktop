import Foundation
import Testing
import VHContract
import VHCore
@testable import VHNodes
@testable import VHTransport

/// Share links: what the form sends, where a link opens, and what became of its downloads.
@Suite struct ShareLinkTests {
    typealias Draft = ShareLinkDraft
    static let folder = Draft.Item(vaultID: 4, entryID: 10, path: "/Films", name: "Films", isDirectory: true)
    static let file = Draft.Item(vaultID: 4, entryID: 30, path: "/report.pdf", name: "report.pdf", isDirectory: false)
    static let current = Draft.Abilities(addresses: true, downloads: true)
    static let roles = [role(21, "share_browse_download"), role(22, "share_download_only"), role(23, "share_upload_dropbox")]

    static func role(_ id: Int64, _ name: String) -> WsModel.VaultRole {
        .init(id: id, name: name, description: "", createdAt: 0, updatedAt: 0, permissions: [])
    }

    static func link(type: String = "download", access: String = "public", people: [String?]? = [],
                     through: WsModel.ShareThrough? = nil, expires: String? = nil) -> WsModel.ShareLink {
        .init(id: "s-1", vaultID: 4, rootEntryID: 10, rootPath: "/Films", targetType: "directory", linkType: type,
              accessMode: access, recipients: people?.map { .init(email: $0, vaultRoleID: 22) }, vaultRoleID: 22,
              allowedOps: 11, name: "Films", publicLabel: "Films", createdBy: 1, createdAt: "2026-12-01T10:00:00Z",
              updatedAt: "2026-12-01T10:00:00Z", expiresAt: expires, accessCount: 0, downloadCount: 0, uploadCount: 0,
              duplicatePolicy: "reject", allowedMimeTypes: [], blockedMimeTypes: [], allowedExtensions: [],
              blockedExtensions: [], through: through, notify: true, metadata: [:])
    }

    // MARK: A new link

    /// Worth: a link for two people is one download link with both on it, and the role that lets them do just that.
    @Test func aDownloadForNamedPeople() throws {
        var draft = Draft(for: Self.folder, starting: .init(), expires: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(draft.gives == .access)  // a folder is looked through unless somebody says otherwise
        draft.gives = .download
        draft.named = true
        #expect(draft.missing == "Add at least one address.")
        draft.emails = ["alex@example.com", "sam@example.com"]
        #expect(draft.missing == nil)
        let sent = draft.creating(Self.folder, roles: Self.roles, on: Self.current)
        #expect(sent.linkType == .download && sent.accessMode == .emailValidated && sent.targetType == .directory)
        #expect(sent.allowedOps == .array([.metadata, .list, .download]))
        #expect(sent.publicRoleAssignment?.wrapped?.vaultRoleID == .value(22))
        #expect(sent.recipientRoleAssignments?.wrapped?.map(\.email) == draft.emails)
        #expect(sent.recipientRoleAssignments?.wrapped?.allSatisfy { $0.roleAssignment?.vaultRoleID == .value(22) } == true)
        #expect(sent.expiresAt == .value(.string("2027-01-15T08:00:00Z")) && sent.notify == true)
        #expect(sent.through == .value(.init(nodeID: .null, address: .null)))
    }

    /// Worth: an older server refuses a whole link over one member it doesn't know.
    @Test func anOlderServerGetsNothingItDoesNotKnow() throws {
        let sent = Draft(for: Self.file, expires: nil).creating(Self.file, roles: nil, on: .init())
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sent)) as? [String: Any]
        #expect(json?["through"] == nil && json?["notify"] == nil)
        #expect(sent.publicRoleAssignment?.wrapped?.vaultRoleName == .value("share_download_only"))  // the roles can't be read
        #expect(sent.expiresAt == .null)
    }

    /// Worth: every kind of link can be given to a linked server, and what was picked is what is sent.
    @Test(arguments: ShareGives.allCases) func everyKindGoesThrough(gives: ShareGives) {
        let relay = ShareLinkPlaces.Place(serverID: "relay", address: "https://files.example.com")
        var draft = Draft(for: Self.folder, starting: relay, expires: nil)
        #expect(draft.gives == .access)
        draft.gives = gives
        #expect(draft.creating(Self.folder, roles: Self.roles, on: Self.current).through
            == .value(.init(nodeID: .value("relay"), address: .value("https://files.example.com"))))
    }

    // MARK: Changing one

    /// Worth: saving a link nobody touched must not end anybody's visit.
    @Test func whatWasNotTouchedIsNotSent() {
        var draft = Draft(changing: Self.link(expires: "2027-01-15T08:00:00Z"))
        #expect(draft.changing(roles: Self.roles, on: Self.current) == nil)
        draft.maxDownloads = 3
        #expect(draft.changing(roles: Self.roles, on: Self.current) == .init(id: "s-1", maxDownloads: .value(3)))
    }

    /// Worth: people on an older link, whose addresses nobody kept, stay on it until the list is changed.
    @Test func peopleWithoutAnAddressStay() {
        for people in [[nil, nil], nil] as [[String?]?] {
            var draft = Draft(changing: Self.link(access: "email_validated", people: people))
            #expect(draft.keepsUnnamed && draft.missing == nil)
            draft.label = "Films of the year"
            #expect(draft.changing(roles: Self.roles, on: Self.current)?.recipientRoleAssignments == nil)
            draft.gives = .access  // their role changes with it, and it can't be sent without their addresses
            #expect(draft.missing?.hasPrefix("Add the addresses again") == true)
            draft.emails = ["alex@example.com"]
            #expect(!draft.keepsUnnamed && draft.missing == nil)
            #expect(draft.changing(roles: Self.roles, on: Self.current)?.recipientRoleAssignments?.wrapped?.count == 1)
        }
    }

    /// Worth: a move ends the link people have, so it is sent only when somebody picked another address, and is known before.
    @Test func itMovesAndOpensToEverybody() {
        let link = Self.link(access: "email_validated", people: ["alex@example.com"],
                             through: .init(nodeID: "relay", name: "Relay", address: "https://files.example.com"))
        var draft = Draft(changing: link)
        #expect(!draft.moves)
        draft.place.address = "https://files.example.org"
        #expect(draft.moves && draft.changing(roles: Self.roles, on: Self.current)
            == .init(id: "s-1", through: .value(.init(nodeID: .value("relay"), address: .value("https://files.example.org")))))
        draft.place = .init(link.through)
        draft.gives = .upload
        #expect(!draft.moves)  // what people get is changed at the same address
        draft.gives = .download
        draft.named = false
        let sent = draft.changing(roles: Self.roles, on: Self.current)
        #expect(sent?.accessMode == .value(.public) && sent?.recipientRoleAssignments == .value([]) && sent?.through == nil)
    }

    // MARK: Addresses

    /// Worth: a list pasted from a mail program is read as the people on it, each once.
    @Test func pastedAddresses() {
        let (emails, rest) = ShareRecipients.read("Alex Smith <Alex@example.com>, sam@example.com; alex@example.com\nnobody")
        #expect(emails == ["alex@example.com", "sam@example.com"])
        #expect(rest == ["nobody"])
    }

    static let options = Ws.Share.Through.Options.Response(servers: [
        .init(name: "home", addresses: []),
        .init(nodeID: "relay", peer: 3, name: "Relay", addresses: ["https://files.example.com", "https://files.example.org"]),
        .init(nodeID: "attic", peer: 4, name: "Attic", addresses: ["https://attic.example.net"], problem: "off",
              message: "Attic may not hand out this server's links yet.", fix: "allow"),
    ])

    /// Worth: a new link starts at the last address that still takes one, else at the first that people can reach, and
    /// never at a server that can't hand it out.
    @Test func whereANewLinkStarts() {
        let places = ShareLinkPlaces(Self.options, nodeName: "Home")
        let second = ShareLinkPlaces.Place(serverID: "relay", address: "https://files.example.org")
        #expect(places.hasChoice && places.servers.map(\.name) == ["Home", "Relay", "Attic"])
        #expect(places.start(last: nil) == places.servers[1].places[0])  // home has no address that others reach
        #expect(places.start(last: .init()) == .init())                 // but it was wanted
        #expect(places.start(last: .init(stored: second.stored)) == second)
        #expect(places.start(last: places.servers[2].places[0]) == places.servers[1].places[0])
        #expect(places.servers[2].unavailable == "Not allowed yet" && places.servers[2].canAllow && !places.servers[1].canAllow)
        #expect(places.resolved(.init(serverID: "relay", address: "https://old.example.com")) == places.servers[1].places[0])
        #expect(!ShareLinkPlaces(nil, nodeName: "Home").hasChoice)
    }

    /// Worth: opening the form of a link whose address is gone must not move it, which would end it for everybody.
    @Test(arguments: [("relay", "https://old.example.com", "address_gone"), ("gone", "https://gone.example.com", "unlinked"),
                      ("attic", "https://attic.example.net", "declined"), ("relay", "https://files.example.com", "a_newer_one")])
    func aLinkStaysWhereItIs(server: String, address: String, problem: String) {
        let through = WsModel.ShareThrough(nodeID: server, name: "Relay", address: address, problem: problem, message: "Why.")
        let places = ShareLinkPlaces(Self.options, nodeName: "Home", current: through)
        var draft = Draft(changing: Self.link(through: through))
        draft.place = places.resolved(draft.place)
        #expect(!draft.moves && draft.changing(roles: Self.roles, on: Self.current) == nil)
        #expect(through.opensNowhere == (problem != "address_gone"))
        #expect(through.state == (problem == "address_gone" ? "Old address" : "Doesn’t open"))
    }

    /// Worth: a link that the other server's admin ended says by whom, stays put, and isn't offered to that server again,
    /// which would only be refused.
    @Test func aStoppedLinkGoesSomewhereElse() {
        let through = WsModel.ShareThrough(nodeID: "relay", name: "Relay", address: "https://files.example.com",
                                           problem: "stopped", message: "An admin of Relay has ended this link there.")
        let places = ShareLinkPlaces(Self.options, nodeName: "Home", current: through)
        #expect(through.opensNowhere && through.state == "Stopped by Relay")
        #expect(places.resolved(.init(through)) == .init(through))
        #expect(!places.isOpen(.init(serverID: "relay", address: "https://files.example.org")))
        #expect(places.servers[1].unavailable == "Stopped there" && places.isOpen(.init()))
    }

    /// Worth: a server is said to hand out links only once both have agreed, and the row says what it waits for.
    @Test func theProxyMirrorTakesTwo() {
        var pair = ProxyMirror(allow: true, serve: false, peerServes: nil, peerAllows: true, asks: [])
        #expect(!pair.isOn(.allow) && pair.status(.allow, with: "Relay")?.hasSuffix("waiting for an answer there") == true)
        #expect(pair.status(.serve, with: "Relay") == nil)
        pair.peerServes = true
        pair.addresses = ["https://files.example.com", "https://files.example.org:8443"]
        #expect(pair.status(.allow, with: "Relay")
            == "Relay hands out this server’s links at files.example.com and files.example.org:8443")
        pair.speed = 5_000_000
        #expect(pair.status(.allow, with: "Relay")?.hasSuffix(", at 5 MB/s at most") == true)
    }

    // MARK: The quota of a linked server

    static let us = Locale(identifier: "en_US")

    /// Worth: whoever shares hears before that a link won't fit, in the console's words, and nothing when it does.
    @Test func whatDoesNotFitIsSaidBefore() {
        let quota = WsModel.ShareQuota(volume: 3_000_000_000_000, left: 412_000_000_000, period: "1d")
        #expect(ShareQuotaText.warning(bytes: 677_000_000_000, quota: quota, server: "Relay", locale: Self.us)
            == "Relay has 412 GB of 3 TB per day left for links now, and this is 677 GB. Downloads are refused there until there is room again.")
        #expect(ShareQuotaText.warning(bytes: 677_000_000_000, quota: .init(volume: 500_000_000_000, left: 0, period: "1m"),
                                       server: "Relay", locale: Self.us)
            == "Nobody can download this through Relay: it is 677 GB, and the quota there is 500 GB per month. Whoever runs it can raise that.")
        #expect(ShareQuotaText.warning(bytes: 412_000_000_000, quota: quota, server: "Relay") == nil)
        #expect(ShareQuotaText.warning(bytes: .max, quota: nil, server: "Relay") == nil)
    }

    /// Worth: only a size that a download really has is held against the quota: not an upload's, nor a folder's to look through.
    @Test func whatOneDownloadTakes() {
        let folder = Draft.Item(vaultID: 4, entryID: 10, path: "/Films", name: "Films", isDirectory: true, size: 900)
        let file = Draft.Item(vaultID: 4, entryID: 30, path: "/a.mov", name: "a.mov", isDirectory: false, size: 700)
        var draft = Draft(for: folder, expires: nil)
        #expect(draft.bytes(of: folder) == nil)
        draft.gives = .download
        #expect(draft.bytes(of: folder) == 900 && draft.bytes(of: Self.folder) == nil)
        draft.gives = .upload
        #expect(draft.bytes(of: folder) == nil)
        draft = Draft(for: file, expires: nil)
        draft.gives = .access
        #expect(draft.bytes(of: file) == 700)
        var link = Self.link()
        #expect(Draft(changing: link).bytes(of: nil) == nil)
        link.transfers = .init(running: 0, interrupted: 0, complete: 0, refused: Self.refused)
        #expect(Draft(changing: link).bytes(of: nil) == 677_000_000_000)
    }

    static let refused = WsModel.ShareRefusal(at: 1_798_000_000, upload: false, needs: 677_000_000_000, left: 412_000_000_000,
                                              volume: 3_000_000_000_000, period: "1d", room: 1_798_300_000, reference: "7F3K-92QD")

    /// Worth: the person who shared can pass on the numbers and the reference, and hears when it can never work.
    @Test func aRefusalHasItsNumbers() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let text = ShareQuotaText.text(Self.refused, locale: Self.us, timeZone: utc)
        #expect(text.hasPrefix("It needed 677 GB, and the share quota there had 412 GB of 3 TB per day left. There is room from about "))
        #expect(text.contains("December") && text.hasSuffix("Reference: 7F3K-92QD."))
        var never = Self.refused
        (never.room, never.upload) = (nil, true)
        #expect(ShareQuotaText.text(never, locale: Self.us).contains("With that quota it can never start."))
        #expect(ShareQuotaText.title(never, server: "Relay") == "An upload was refused at Relay")
    }

    private static func push(_ command: String, _ json: String) throws -> UnsolicitedMessage {
        UnsolicitedMessage(command: command, status: nil, requestId: nil,
                           data: try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)), message: nil, frame: .null)
    }

    /// Worth: both new pushes are read, each only as what it is, and one that asks nothing this version knows says nothing.
    @Test func theNewPushesAreRead() throws {
        let refused = try Self.push(ShareDownloadRefused.command, """
            {"share_id": "s-1", "share_name": "Films", "package": false, "vault_id": 4, "server": "Relay",
             "refused": {"at": 5, "upload": false, "needs": 677000000000, "left": 412000000000, "volume": 3000000000000,
                         "period": "1d", "room": null, "reference": "7F3K-92QD"}}
            """)
        let event = try #require(ShareDownloadRefused(refused))
        #expect(ShareTransferNotification(event, node: NodeID(rawValue: "n")).title == "“Films”: a download was refused at Relay")
        #expect(ShareTransferNoticed(refused) == nil && ProxyMirrorAsked(refused) == nil)
        let asked = try Self.push(ProxyMirrorAsked.command, #"{"peer": 3, "name": "Relay", "asks": ["allow", "something_new"]}"#)
        #expect(ProxyMirrorAsked(asked)?.asks == [.allow] && ShareDownloadRefused(asked) == nil)
        #expect(ProxyMirrorAsked(try Self.push(ProxyMirrorAsked.command, #"{"peer": 3, "name": "Relay", "asks": []}"#)) == nil)
    }

    // MARK: Downloads

    static func transfer(_ state: String, sent: Int64, speed: Int64? = nil, reason: String? = nil) -> WsModel.ShareTransfer {
        .init(id: 7, shareID: "s-1", name: "Films.zip", userAgent: "Mozilla/5.0 (Windows NT 10.0) Chrome/131.0 Safari/537",
              sizeBytes: 1_000_000_000, sentBytes: sent, speed: speed, state: state, reason: reason, resumes: 0,
              startedAt: 1000, movedAt: 2000, endedAt: state == "running" ? nil : 2000)
    }

    /// Worth: "100%" and "Complete" are said only about a download that got all of it.
    @Test func howFarADownloadIs() {
        let now = Date(timeIntervalSince1970: 2010), us = Locale(identifier: "en_US")
        let running = Self.transfer("running", sent: 999_999_999, speed: 10_000_000)
        #expect(ShareTransferText.percent(running) == 99)
        #expect(ShareTransferText.progress(Self.transfer("running", sent: 420_000_000, speed: 2_000_000), now: now, locale: us)
            == "42% of 1 GB · 2 MB/s · about 5 min left")
        #expect(ShareTransferText.progress(Self.transfer("interrupted", sent: 510_000_000), now: now, locale: us)
            == "stopped at 51% of 1 GB, just now")
        #expect(ShareTransferText.who(running) == "Somebody with Chrome on Windows")
        let all = WsModel.ShareTransfers(running: 1, interrupted: 1, complete: 0, latest: running)
        #expect(ShareTransferText.line(all, now: now, locale: us)?.hasSuffix(", and 1 more") == true)
        #expect(ShareTransferText.line(.init(running: 0, interrupted: 0, complete: 0)) == nil)
    }

    /// Worth: a Mac that was away says what it missed once, and says nothing about what was before it first asked.
    @Test func whatWasMissed() throws {
        let node = NodeID(rawValue: "node")
        let notice = { (id: Int64) in
            WsModel.ShareTransferNotice(id: id, kind: "complete", at: 2000, shareID: "s-1", shareName: "Films", package: false,
                                        vaultID: 4, transfer: Self.transfer("complete", sent: 1_000_000_000))
        }
        let one = ShareTransferNotification.missed([notice(1)], node: node, nodeName: "Home")
        #expect(one.map(\.title) == ["“Films” was downloaded"] && one.map(\.body) == ["Somebody has all of it."])
        let many = ShareTransferNotification.missed((1...5).map(notice), node: node, nodeName: "Home")
        #expect(many.map(\.title) == ["5 downloads of your links"])

        let suite = "ShareLinkTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let seen = ShareTransfersSeen(defaults: defaults)
        #expect(seen.last(node) == nil)
        seen.heard(node, at: 2000)
        seen.heard(node, at: 1500)
        #expect(seen.last(node) == 2000)
    }

    /// Worth: only the server's own push is taken for one, and what it says is read whole.
    @Test func thePushIsRead() throws {
        let data = """
        {"notice": {"id": 1, "kind": "interrupted", "at": 5, "share_id": "s-1", "share_name": "Films", "package": false,
          "vault_id": 4, "transfer": {"id": 7, "share_id": "s-1", "name": "Films.zip", "email": null, "user_agent": null,
          "size_bytes": 10, "sent_bytes": 5, "speed": null, "state": "interrupted", "reason": "stalled", "resumes": 0,
          "started_at": 1, "moved_at": 2, "ended_at": 3}}}
        """
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(data.utf8))
        let message = UnsolicitedMessage(command: ShareTransferNoticed.command, status: nil, requestId: nil, data: read,
                                         message: nil, frame: .null)
        #expect(ShareTransferNoticed(message)?.notice.transfer.sentBytes == 5)
        #expect(LockboxChange(message) == nil)
    }

    // MARK: The web console

    /// Worth: a vault opens at the address the server gives, and nothing but a web address is ever opened.
    @Test func theConsoleIsWhereTheServerSays() {
        var node = NodeProtocol(state: .negotiated, version: 1)
        #expect(node.vaultPage(3) == nil)
        node.consoleURL = NodeProtocol.console("https://vault.example.com")
        #expect(node.vaultPage(3)?.absoluteString == "https://vault.example.com/vaults/3")
        for wrong in ["file:///etc/passwd", "javascript:alert(1)", "vault.example.com", "", nil] {
            #expect(NodeProtocol.console(wrong) == nil)
        }
    }
}
