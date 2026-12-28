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
                     via: WsModel.ShareLink.Via? = nil, expires: String? = nil) -> WsModel.ShareLink {
        .init(id: "s-1", vaultID: 4, rootEntryID: 10, rootPath: "/Films", targetType: "directory", linkType: type,
              accessMode: access, recipients: people?.map { .init(email: $0, vaultRoleID: 22) }, vaultRoleID: 22,
              allowedOps: 11, name: "Films", publicLabel: "Films", createdBy: 1, createdAt: "2026-12-01T10:00:00Z",
              updatedAt: "2026-12-01T10:00:00Z", expiresAt: expires, accessCount: 0, downloadCount: 0, uploadCount: 0,
              duplicatePolicy: "reject", allowedMimeTypes: [], blockedMimeTypes: [], allowedExtensions: [],
              blockedExtensions: [], via: via, viaDenied: false, notify: true, metadata: [:])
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
        #expect(sent.expiresAt == .value(.string("2027-01-15T08:00:00Z")) && sent.via == .null && sent.notify == true)
    }

    /// Worth: an older server refuses a whole link over one member it doesn't know.
    @Test func anOlderServerGetsNothingItDoesNotKnow() throws {
        let sent = Draft(for: Self.file, expires: nil).creating(Self.file, roles: nil, on: .init())
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sent)) as? [String: Any]
        #expect(json?["via"] == nil && json?["notify"] == nil)
        #expect(sent.publicRoleAssignment?.wrapped?.vaultRoleName == .value("share_download_only"))  // the roles can't be read
        #expect(sent.expiresAt == .null)
    }

    /// Worth: a linked server hands out downloads only, so nothing else may be sent to one.
    @Test func onlyADownloadGoesThroughAnotherServer() {
        let relay = ShareLinkPlaces.Place(serverID: "relay", address: "https://files.example.com")
        var draft = Draft(for: Self.folder, starting: relay, expires: nil)
        #expect(draft.gives == .download)
        #expect(draft.creating(Self.folder, roles: nil, on: Self.current).via == .value("relay"))
        draft.gives = .upload
        #expect(draft.creating(Self.folder, roles: nil, on: Self.current).via == .null)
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

    /// Worth: taking a link back from a linked server, and letting everybody in, say so and change nothing else.
    @Test func itMovesHomeAndOpensToEverybody() {
        let link = Self.link(access: "email_validated", people: ["alex@example.com"],
                             via: .init(nodeID: "relay", name: "Relay", url: "https://files.example.com"))
        var draft = Draft(changing: link)
        draft.place = .init()
        #expect(draft.changing(roles: Self.roles, on: Self.current) == .init(id: "s-1", via: .null))
        draft.place = .init(serverID: "relay", address: "https://files.example.com")
        draft.named = false
        let sent = draft.changing(roles: Self.roles, on: Self.current)
        #expect(sent?.accessMode == .value(.public) && sent?.recipientRoleAssignments == .value([]) && sent?.via == nil)
    }

    // MARK: Addresses

    /// Worth: a list pasted from a mail program is read as the people on it, each once.
    @Test func pastedAddresses() {
        let (emails, rest) = ShareRecipients.read("Alex Smith <Alex@example.com>, sam@example.com; alex@example.com\nnobody")
        #expect(emails == ["alex@example.com", "sam@example.com"])
        #expect(rest == ["nobody"])
    }

    /// Worth: the choice shows every address of every server, starts at the last one, and never at one that is away.
    @Test func placesAreGroupedByServer() {
        let home = ShareLinkPlaces.Server(serverID: nil, name: "Home", addresses: [])
        let relay = ShareLinkPlaces.Server(serverID: "relay", name: "Relay",
                                           addresses: ["https://files.example.com", "https://files.example.org"])
        var places = ShareLinkPlaces(servers: [home, relay])
        let second = ShareLinkPlaces.Place(serverID: "relay", address: "https://files.example.org")
        #expect(places.hasChoice && places.servers.flatMap(\.places).count == 3)
        #expect(places.start(last: nil) == relay.places[0])  // home has no address that others reach
        #expect(places.start(last: .init()) == .init())      // but it was wanted
        #expect(places.start(last: .init(stored: second.stored)) == second)
        #expect(places.resolved(.init(serverID: "relay", address: "https://old.example.com")) == relay.places[0])
        places.servers[1].unavailable = "Not available at the moment"
        #expect(places.start(last: second) == .init())
        #expect(!ShareLinkPlaces(servers: [home]).hasChoice)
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
