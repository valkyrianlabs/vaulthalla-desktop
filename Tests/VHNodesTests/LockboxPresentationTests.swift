import Foundation
import Testing
import VHContract
import VHCore
import VHLockbox
import VHVaultKeys
@testable import VHNodes

/// What the Lockboxes section shows and decides without a view: rows per state, the create form, the opened layout,
/// failure wording, the notification and the concealed pasteboard.
@Suite struct LockboxPresentationTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let nowSeconds: Int64 = 1_800_000_000

    static func lockbox(_ state: String, opener: String = "device", expiresIn: Int64 = 86_400,
                        sealedAt: Int64? = nil, sealedUntil: Int64? = nil, title: String = "Router admin")
        -> WsModel.Lockbox
    {
        WsModel.Lockbox(id: UUID().uuidString.lowercased(), ownerID: 11, title: title,
                        templateSha256: String(repeating: "a", count: 64), state: state, openerKind: opener,
                        openerKeySha256: String(repeating: "b", count: 64), createdAt: nowSeconds - 3_600,
                        expiresAt: nowSeconds + expiresIn, sealedAt: sealedAt, sealedUntil: sealedUntil)
    }

    // MARK: - Rows

    @Test func openRowWaitsAndCanBeRevoked() {
        let row = LockboxRow(Self.lockbox("open"), holdsKey: true, now: Self.now)
        #expect(row.state == .open)
        #expect(row.stateLabel == "Waiting")
        #expect(row.tone == .info)
        #expect(row.opener == .thisMac)
        #expect(row.deadline == .linkCloses(Self.now.addingTimeInterval(86_400)))
        #expect(row.canRevoke && !row.canOpen && !row.canDelete && !row.canSendAgain && row.isLive)
    }

    @Test func openRowPastItsExpiryReadsExpired() {
        let row = LockboxRow(Self.lockbox("open", expiresIn: -60), holdsKey: true, now: Self.now)
        #expect(row.state == .expired)
        #expect(row.stateLabel == "Expired")
        #expect(row.deadline == .none)
        #expect(row.canSendAgain && row.canDelete && !row.canRevoke)
        #expect(row.stateDetail.contains("before anyone answered"))
    }

    @Test func sealedRowThisMacHoldsTheKeyForIsReadyToOpen() {
        let until = Self.nowSeconds + 7 * 86_400
        let row = LockboxRow(Self.lockbox("sealed", sealedAt: Self.nowSeconds - 60, sealedUntil: until),
                             holdsKey: true, now: Self.now)
        #expect(row.stateLabel == "Ready to open")
        #expect(row.tone == .ok)
        #expect(row.canOpen && row.canRevoke && !row.canDelete)
        #expect(row.deadline == .answerWiped(Date(timeIntervalSince1970: TimeInterval(until))))
        #expect(row.sortState == 0)
    }

    @Test func sealedRowForAnotherOpenerIsAnsweredButNotOpenableHere() {
        let other = LockboxRow(Self.lockbox("sealed", sealedAt: Self.nowSeconds), holdsKey: false, now: Self.now)
        #expect(other.opener == .otherDevice)
        #expect(other.stateLabel == "Answered")
        #expect(!other.canOpen && other.canRevoke)
        #expect(other.stateDetail.contains("device that asked"))

        let console = LockboxRow(Self.lockbox("sealed", opener: "console", sealedAt: Self.nowSeconds),
                                 holdsKey: false, now: Self.now)
        #expect(console.opener == .console)
        #expect(console.opener.text == "Web console")
        #expect(!console.canOpen)
        #expect(console.stateDetail.contains("web console"))
    }

    @Test func sealedRowPastRetentionReadsExpiredAndSaysTheAnswerWasDeleted() {
        let row = LockboxRow(Self.lockbox("sealed", sealedAt: Self.nowSeconds - 100, sealedUntil: Self.nowSeconds - 1),
                             holdsKey: true, now: Self.now)
        #expect(row.state == .expired)
        #expect(row.stateDetail.contains("Nobody opened the answer in time"))
    }

    @Test func finishedRows() {
        let collected = LockboxRow(Self.lockbox("collected", sealedAt: 1), holdsKey: false, now: Self.now)
        #expect(collected.stateLabel == "Collected")
        #expect(collected.tone == .neutral)
        #expect(collected.canDelete && !collected.canSendAgain && !collected.canRevoke && !collected.isLive)

        let revoked = LockboxRow(Self.lockbox("revoked"), holdsKey: false, now: Self.now)
        #expect(revoked.stateLabel == "Revoked")
        #expect(revoked.canDelete && !revoked.canSendAgain)

        let expired = LockboxRow(Self.lockbox("expired"), holdsKey: false, now: Self.now)
        #expect(expired.stateLabel == "Expired")
        #expect(expired.canDelete && expired.canSendAgain)

        let lost = LockboxRow(Self.lockbox("lost", sealedAt: 1), holdsKey: false, now: Self.now)
        #expect(lost.stateLabel == "Lost")
        #expect(lost.tone == .warn)
        #expect(lost.canDelete && lost.canSendAgain && !lost.canOpen)
        #expect(lost.stateDetail.contains("Send the request again"))
    }

    @Test func unknownStateIsKeptInWordsAndNothingIsOffered() {
        let row = LockboxRow(Self.lockbox("on_hold"), holdsKey: true, now: Self.now)
        #expect(row.state == .other("on_hold"))
        #expect(row.stateLabel == "On hold")
        #expect(row.tone == .neutral)
        #expect(!row.canOpen && !row.canRevoke && !row.canDelete && !row.canSendAgain)
    }

    @Test func rowsAreNewestFirstAndFilterByTitleStateAndOpener() {
        var older = Self.lockbox("open", title: "Wi-Fi at the office")
        older.createdAt -= 10_000
        let newer = Self.lockbox("sealed", title: "Router admin")
        let rows = LockboxRow.rows([older, newer], held: [newer.id], now: Self.now)
        #expect(rows.map(\.id) == [newer.id, older.id])
        #expect(LockboxRow.rows([older, newer], held: [newer.id], filter: "wi-fi", now: Self.now).map(\.id) == [older.id])
        #expect(LockboxRow.rows([older, newer], held: [newer.id], filter: "ready", now: Self.now).map(\.id) == [newer.id])
        #expect(LockboxRow.rows([older, newer], held: [], filter: "this mac", now: Self.now).isEmpty)
        #expect(rows[0].accessibilityLabel == "Router admin, Ready to open. Opens on this Mac.")
    }

    @Test func emptyTitleReadsUntitled() {
        #expect(LockboxRow(Self.lockbox("open", title: "  "), holdsKey: false).title == LockboxCopy.untitled)
    }

    // MARK: - Create form

    @Test func emptyDraftNeedsATitleAndAField() {
        let draft = LockboxDraft(from: "Cooper")
        #expect(draft.problems == [.title, .noFields])
        #expect(!draft.isReady)
        #expect(draft.from == "Cooper")
        #expect(draft.expiry == .oneWeek)
    }

    @Test func presetFillsTheTitleOnceAndAppendsItsFields() throws {
        var draft = LockboxDraft()
        draft.add(.websiteLogin)
        #expect(draft.title == "Website login")
        #expect(draft.fields.map(\.label) == ["Sign-in page", "Username or email", "Password"])
        draft.add(.apiKey)
        #expect(draft.title == "Website login")
        #expect(draft.fields.count == 6)
        #expect(draft.isReady)
        let built = try draft.builder().build()
        #expect(built.template.fields.map(\.id) == ["sign_in_page", "username_or_email", "password",
                                                    "service_or_endpoint", "key_id", "api_key"])
        #expect(built.template.fields[2].required)
        #expect(built.template.fields[4].hint == "If the key has a separate ID")
    }

    @Test func fieldsAreAddedRemovedAndReordered() {
        var draft = LockboxDraft()
        let a = draft.addField(kind: .username)
        let b = draft.addField(kind: .password)
        let c = draft.addField()
        draft.move(c, by: -1)
        #expect(draft.fields.map(\.id) == [a, c, b])
        #expect(!draft.canMove(a, by: -1) && draft.canMove(a, by: 1))
        draft.move(a, by: -1)
        #expect(draft.fields.map(\.id) == [a, c, b])
        draft.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(draft.fields.map(\.id) == [c, b, a])
        draft.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(draft.fields.map(\.id) == [a, c, b])
        draft.remove(c)
        #expect(draft.fields.map(\.id) == [a, b])
    }

    @Test func limitsMirrorTheTemplateBuilder() {
        var draft = LockboxDraft()
        draft.title = "Access"
        let field = draft.addField()
        #expect(draft.problems == [.label(field)])
        #expect(draft.problem(for: field) == .label(field))
        draft.fields[0].label = "   "
        #expect(draft.problems == [.label(field)])
        draft.fields[0].label = String(repeating: "é", count: LockboxTemplate.maxLabel)
        #expect(draft.isReady)
        draft.fields[0].label += "é"
        #expect(draft.problems == [.label(field)])
        draft.fields[0].label = "Password"
        draft.fields[0].hint = String(repeating: "h", count: LockboxTemplate.maxHint + 1)
        #expect(draft.problems == [.hint(field)])
        draft.fields[0].hint = ""
        draft.title = String(repeating: "t", count: LockboxTemplate.maxTitle + 1)
        draft.from = String(repeating: "f", count: LockboxTemplate.maxFrom + 1)
        draft.message = String(repeating: "m", count: LockboxTemplate.maxMessage + 1)
        #expect(draft.problems == [.title, .from, .message])
        draft = LockboxDraft()
        draft.title = "Many"
        for _ in 0...LockboxTemplate.maxFields { draft.fields.append(.init(label: "x")) }
        #expect(draft.problems == [.tooManyFields])
    }

    @Test func aDraftWithinEveryFieldLimitCanStillBeTooLarge() {
        var draft = LockboxDraft()
        draft.title = "Big"
        // Three-byte characters: within the code point limits, over the 16 KiB byte limit.
        for _ in 0..<LockboxTemplate.maxFields {
            draft.fields.append(.init(label: "Field", hint: String(repeating: "€", count: LockboxTemplate.maxHint)))
        }
        #expect(draft.problems == [.tooLarge])
    }

    @Test func readyIsExactlyWhenTheBuilderBuilds() {
        var drafts: [LockboxDraft] = []
        var ok = LockboxDraft(from: "Cooper")
        ok.add(.database)
        drafts.append(ok)
        var spaces = ok
        spaces.title = "  Database  "
        spaces.fields[0].label = "  Host "
        drafts.append(spaces)
        var blankTitle = ok
        blankTitle.title = " "
        drafts.append(blankTitle)
        var noFields = ok
        noFields.fields = []
        drafts.append(noFields)
        for draft in drafts {
            #expect(draft.isReady == ((try? draft.builder().build()) != nil))
        }
        #expect((try? spaces.builder().build())?.template.title == "Database")
        #expect((try? spaces.builder().build())?.template.fields.first?.label == "Host")
    }

    @Test func sendAgainStartsFromTheEarlierTemplate() throws {
        var earlier = LockboxDraft(from: "Ops")
        earlier.add(.wifi)
        earlier.message = "For the guest network"
        earlier.allowNote = true
        let template = try earlier.builder().build().template
        let again = LockboxDraft(template: template, from: "Cooper")
        #expect(again.title == "Wi-Fi network")
        #expect(again.from == "Ops")
        #expect(again.message == "For the guest network")
        #expect(again.allowNote && !again.allowExtra)
        #expect(again.fields.map(\.label) == ["Network name", "Password", "Security"])
        #expect(again.fields.map(\.required) == [true, true, false])
        #expect(try again.builder().build().text == earlier.builder().build().text)

        var unsigned = template
        unsigned.from = ""
        #expect(LockboxDraft(template: unsigned, from: "Cooper").from == "Cooper")
    }

    @Test func expiryChoicesInSeconds() {
        #expect(LockboxExpiry.oneDay.seconds == 86_400)
        #expect(LockboxExpiry.thirtyDays.seconds == 30 * 86_400)
        #expect(LockboxExpiry.allCases.map(\.title) == ["1 day", "3 days", "1 week", "2 weeks", "30 days"])
    }

    // MARK: - Ready-to-send message

    @Test func shareMessageCarriesTheLinkAndTheSigner() {
        let text = LockboxCopy.shareMessage(title: "Website login", from: "Cooper",
                                            link: "https://vault.example.com/lockbox#t.k", until: "Dec 8")
        #expect(text.hasPrefix("Hi, could you send me website login through this secure link?"))
        #expect(text.contains("\nhttps://vault.example.com/lockbox#t.k\n"))
        #expect(text.contains("The link works until Dec 8."))
        #expect(text.hasSuffix("\n\nCooper"))
        let acronym = LockboxCopy.shareMessage(title: "API key", from: " ", link: "/lockbox#x", until: nil)
        #expect(acronym.contains("send me API key through"))
        #expect(!acronym.contains("works until"))
        #expect(acronym.hasSuffix("only I can open it."))
    }

    // MARK: - Opened layout

    static func opened(_ json: String, allowExtra: Bool = true, allowNote: Bool = true) throws -> OpenedLockbox {
        var builder = LockboxTemplateBuilder(title: "Router admin", allowExtra: allowExtra, allowNote: allowNote)
        builder.addField(label: "Username", kind: .username, required: true)
        builder.addField(label: "Password", kind: .password, required: true)
        builder.addField(label: "Private key", kind: .secret, hint: "Only if you use one")
        let template = try builder.build().template
        let payload = try LockboxPayload.parse(SecretBytes(Array(json.utf8)), template: template)
        return OpenedLockbox(lockbox: lockbox("sealed"), template: template, payload: payload)
    }

    @Test func openedLayoutListsAnswersThenExtrasThenTheNote() throws {
        let opened = try Self.opened(#"""
        {"v":1,"fields":{"password":"hunter2","username":"admin","private_key":"-----BEGIN-----\nabc"},
         "extra":[{"label":"PIN","value":"1234"},{"label":" ","value":"x"}],"note":"Rotate it monthly"}
        """#)
        let layout = LockboxOpenedLayout(opened)
        #expect(layout.answers.map(\.label) == ["Username", "Password", "Private key"])
        #expect(layout.answers.map(\.kind) == [.username, .password, .secret])
        #expect(layout.answers[2].isMultiline && !layout.answers[0].isMultiline)
        #expect(layout.answers[2].hint == "Only if you use one")
        #expect(layout.extras.map(\.label) == ["PIN", "Added field 2"])
        #expect(layout.note?.isMultiline == true)
        #expect(layout.missingRequired.isEmpty)
        #expect(Set(layout.all.map(\.id)).count == 6)
        #expect(layout.all.map { opened.reveal($0) } == ["admin", "hunter2", "-----BEGIN-----\nabc", "1234", "x",
                                                         "Rotate it monthly"])
        #expect(layout.extras[0].accessibilityKind == "Added by them")
        #expect(layout.answers[1].accessibilityKind == "Password")
    }

    @Test func openedLayoutNamesEmptyRequiredFields() throws {
        let opened = try Self.opened(#"{"v":1,"fields":{"username":"admin"}}"#)
        let layout = LockboxOpenedLayout(opened)
        #expect(layout.answers.map(\.label) == ["Username"])
        #expect(layout.missingRequired == ["Password"])
        #expect(layout.note == nil && layout.extras.isEmpty)
        #expect(LockboxCopy.missing(layout.missingRequired) == "They left “Password” empty, though you marked it required.")
        #expect(LockboxOpenedLayout(try Self.opened(#"{"v":1,"note":""}"#)).isEmpty)
    }

    // MARK: - Failure wording

    @Test func everyFlowErrorSaysSomethingDifferent() {
        let errors: [LockboxFlowError] = [
            .unavailable, .template(.title), .key(.unusable("no enclave")),
            .keyStore(.store("errSecIO"), revoked: true), .keyStore(.corrupt("x"), revoked: false),
            .keyStore(.badLockboxID, revoked: true), .node(.denied("Permission denied")),
            .nodeMismatch("the node recorded another key"), .notThisMac, .notFound, .gone(.lost), .gone(.expired),
            .gone(.revoked), .gone(.collected), .notSealed(.open), .templateMismatch, .cancelled,
            .keyUnavailable("locked"), .envelopeInvalid("bad tag"), .answersInvalid(.malformed),
        ]
        let titles = errors.map { LockboxCopy.problem($0).title }
        #expect(Set(titles).count == titles.count)
        #expect(LockboxCopy.problem(.cancelled).tone == .info)
        #expect(LockboxCopy.problem(.templateMismatch).tone == .danger)
        #expect(LockboxCopy.problem(.node(.denied("Permission denied"))).detail == "Permission denied")
        #expect(LockboxCopy.problem(.nodeMismatch("the node recorded another key")).detail
            .hasPrefix("The node recorded another key."))
        #expect(LockboxCopy.problem(.keyStore(.store("e"), revoked: true)).detail.contains("withdrawn"))
        #expect(!LockboxCopy.problem(.keyStore(.store("e"), revoked: false)).detail.contains("withdrawn"))
        #expect(LockboxCopy.problem(.template(.label(2))).detail.contains("Field 3"))
    }

    // MARK: - Key items

    @Test func onlyTheCredentialOwnerKeepsLockboxKeys() throws {
        let memory = MemoryAccountItemStore()
        let store = LockboxKeyStore(leased: LeasedAccountItems(items: memory, lease: nil))
        let item = LockboxKeyItem(nodeID: NodeID(rawValue: "node-a"), lockboxID: UUID().uuidString.lowercased(),
                                  kind: .software, storedRepresentation: Data([1]), publicKey: Data([2]),
                                  template: "{}")
        #expect(throws: LockboxKeyStore.Failure.self) { try store.save(item) }
        #expect(memory.names.isEmpty)
    }

    // MARK: - Notification

    @Test func sealedNotificationNamesTheLockboxAndIsOnePerLockbox() {
        let node = NodeID(rawValue: "node-a")
        let note = LockboxNotice.sealed(node: node, nodeName: "Home lab", lockboxID: "L1", title: " Router admin ")
        #expect(note.id == "node-a|lockbox.sealed|L1")
        #expect(note.title == "Router admin")
        #expect(note.body == "The answer arrived on Home lab and is ready to open on this Mac.")
        #expect(LockboxNotice.sealed(node: node, nodeName: "Home lab", lockboxID: "L1", title: "Renamed").id == note.id)
        #expect(LockboxNotice.sealed(node: node, nodeName: "x", lockboxID: "L1", title: "").title == LockboxCopy.untitled)
        #expect(FleetNotice.lockboxSealed.enabledByDefault && !FleetNotice.lockboxSealed.playsSound)
    }

    @Test func notifiesOnlyASealedLockboxThisMacOpensOnANodeNotMutedOrOnScreen() {
        let yes = LockboxNotice.Facts(state: .sealed, holdsKey: true, muted: false, sectionOnScreen: false, enabled: true)
        #expect(LockboxNotice.shouldPost(yes))
        var f = yes
        f.state = .open
        #expect(!LockboxNotice.shouldPost(f))
        f = yes
        f.holdsKey = false
        #expect(!LockboxNotice.shouldPost(f))
        f = yes
        f.muted = true
        #expect(!LockboxNotice.shouldPost(f))
        f = yes
        f.sectionOnScreen = true
        #expect(!LockboxNotice.shouldPost(f))
        f = yes
        f.enabled = false
        #expect(!LockboxNotice.shouldPost(f))
        #expect(LockboxNotice.shouldWithdraw(.collected) && LockboxNotice.shouldWithdraw(.revoked))
        #expect(!LockboxNotice.shouldWithdraw(.sealed))
    }
}

// MARK: - Concealed pasteboard

@MainActor
final class FakePasteboard: ConcealedPasteboard {
    var changeCount = 0
    var contents: String?
    var concealed = false
    var clears = 0

    func writeConcealed(_ text: String) -> Int {
        changeCount += 1
        contents = text
        concealed = true
        return changeCount
    }

    func clear() {
        changeCount += 1
        contents = nil
        concealed = false
        clears += 1
    }

    /// Another app copies something.
    func otherAppCopies() {
        changeCount += 1
        contents = "theirs"
        concealed = false
    }
}

/// Holds the clear's sleep until released.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

@MainActor
@Suite struct ConcealedClipboardTests {
    @Test func marksTheCopyConcealedAndClearsItAfterNinetySeconds() async {
        let board = FakePasteboard()
        let asked = Asked()
        let clipboard = ConcealedClipboard(pasteboard: board, sleep: { await asked.record($0) })
        await clipboard.copy("hunter2").value
        #expect(await asked.durations == [.seconds(90)])
        #expect(board.clears == 1)
        #expect(board.contents == nil)
        #expect(ConcealedClipboard.concealedType == "org.nspasteboard.ConcealedType")
    }

    @Test func leavesThePasteboardAloneWhenSomethingElseWasCopied() async {
        let board = FakePasteboard()
        let gate = Gate()
        let clipboard = ConcealedClipboard(pasteboard: board, sleep: { _ in await gate.wait() })
        let clear = clipboard.copy("hunter2")
        #expect(board.contents == "hunter2" && board.concealed)
        board.otherAppCopies()
        await gate.release()
        await clear.value
        #expect(board.clears == 0)
        #expect(board.contents == "theirs")
    }

    @Test func aNewerCopyRestartsTheClockAndClearsOnce() async {
        let board = FakePasteboard()
        let gate = Gate()
        let clipboard = ConcealedClipboard(pasteboard: board, sleep: { _ in await gate.wait() })
        let first = clipboard.copy("admin")
        let second = clipboard.copy("hunter2")
        await gate.release()
        await first.value
        await second.value
        #expect(board.clears == 1)
        #expect(board.contents == nil)
    }

    @Test func aCancelledSleepNeverClears() async {
        let board = FakePasteboard()
        let clipboard = ConcealedClipboard(pasteboard: board, sleep: { _ in throw CancellationError() })
        await clipboard.copy("hunter2").value
        #expect(board.clears == 0)
        #expect(board.contents == "hunter2")
    }

    @Test func clearDecision() {
        #expect(ConcealedClipboard.shouldClear(written: 4, current: 4))
        #expect(!ConcealedClipboard.shouldClear(written: 4, current: 5))
        #expect(!ConcealedClipboard.shouldClear(written: nil, current: 4))
    }
}

actor Asked {
    private(set) var durations: [Duration] = []
    func record(_ duration: Duration) { durations.append(duration) }
}
