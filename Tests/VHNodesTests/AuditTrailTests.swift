import Foundation
import Testing
import VHContract
import VHCore
@testable import VHNodes

/// The audit trail (Sources/VHNodes/Audit): how an entry reads, which filters the server is asked for, and paging. Messages are the
/// server's own (core/src/ops, core/src/auth).
@Suite struct AuditEntryTests {
    static let locale = Locale(identifier: "en_US")
    static let calendar = HealthOverviewTests.calendar
    static let noon = HealthOverviewTests.noon
    static let names = AuditNames(vaults: [3: "Offsite Backup"], people: [11: "cooper", 3: "maya"], devices: ["3f9a1c2e5b7d0a46": "Cooper's MacBook"])

    static func event(_ seq: Int64 = 7, _ action: String = "log", _ message: String = "", outcome: String = "success", actor: (Int64, String)? = (11, "cooper"),
                      origin: String = "", vault: Int64? = nil, entry: Int64? = nil, details: String = "{}") -> WsModel.AuditEvent {
        .init(seq: seq, occurredUs: Int64(noon.timeIntervalSince1970) * 1_000_000, occurredAt: "", level: "info", action: action, outcome: outcome,
              actorID: actor?.0, actor: actor?.1 ?? "", origin: origin, vaultID: vault, entryID: entry, message: message, details: details,
              prevHash: "aa", hash: "bb")
    }

    static func entry(_ event: WsModel.AuditEvent, names: AuditNames = names) -> AuditEntry {
        .init(event, names: names, locale: locale, calendar: calendar)
    }

    @Test(arguments: [
        ("auth.login.success", "[auth] cooper signed in", "cooper signed in"),
        ("auth.login.failure", "[auth] sign-in refused for 'cooper': bad password", "Sign-in refused for 'cooper': bad password"),
        ("fs.move", "[fs] cooper moved entry 4127 in vault 3", "cooper moved item 4127 in vault “Offsite Backup”"),
        ("fs.mkdir", "[fs] cooper created folder entry ? in vault 3", "cooper created a folder in vault “Offsite Backup”"),
        ("ops.vaults", "[ops::vaults] cooper deleted vault 8 ('Scratch')", "cooper deleted vault “Scratch”"),
        ("ops.vaults", "[ops::vaults] cooper deleted vault 8", "cooper deleted vault 8"),
        ("vh.fs.get", "vh fs get: cooper read vault 3 entry 9 (12 bytes)", "cooper read vault “Offsite Backup” item 9 (12 bytes)"),
        ("http", "[http] download user=11 vault=3 entry 9", "Download by cooper in vault “Offsite Backup” item 9"),
        ("device.scope.refused", "[device] device 3f9a (scope read) was refused fs.delete", "Device 3f9a (scope read) was refused fs.delete, by cooper"),
        ("rbac.group.member.add", "[rbac] cooper added user 3 to group 2", "cooper added maya to group 2"),
        ("future.thing", "", "Something else: future.thing, by cooper"),
    ])
    func readsAsASentenceWithItsNumbersNamed(_ action: String, _ message: String, _ sentence: String) {
        #expect(Self.entry(Self.event(1, action, message)).sentence == sentence)
    }

    @Test func aNameAtTheStartKeepsItsSpellingAndNobodyIsMadeUp() {
        let unnamed = Self.entry(Self.event(1, "ops.users", "[ops::users] maya created user sam with role auditor", actor: nil))
        #expect(unnamed.sentence == "maya created user sam with role auditor" && unnamed.who == nil)
        #expect(Self.entry(Self.event(1, "x", "moved", actor: (99, ""))).who == "User 99")
        #expect(Self.entry(Self.event(1, "x", "a: b: c")).sentence == "A: b: c, by cooper")
    }

    @Test(arguments: [
        ("device 3f9a1c2e5b7d0a46", "Cooper's MacBook"), ("device 3f9a1c2e5b7d0a46 mcp scope read", "Cooper's MacBook, through an AI app, limited to read"),
        ("device 0000000000000000", "Paired device 0000000000000000"), ("connector 1c0de5ee scope read", "Connected app 1c0de5ee, limited to read"),
        ("somewhere new", "somewhere new"),
    ])
    func saysWhereItCameFrom(_ origin: String, _ words: String) {
        #expect(Self.entry(Self.event(origin: origin, details: #"{"ip":"10.0.0.9"}"#)).origin == words)
    }

    @Test func withoutAnOriginTheAddressIsWhereItCameFromAndElseNothingIs() {
        #expect(Self.entry(Self.event(details: #"{"ip":"10.0.0.9"}"#)).origin == "10.0.0.9")
        #expect(Self.entry(Self.event(details: #"{"ip":""}"#)).origin == nil)
        #expect(Self.entry(Self.event(details: "not json")).details.isEmpty)
    }

    @Test func detailsAreInWordsAndNothingIsLeftOut() {
        let entry = Self.entry(Self.event(details: """
            {"aal":2,"bytes":1000000,"cooldown_until":1800000000,"device_id":41234,"note":false,"reason":null,"ttl_seconds":900,\
            "from":{"role":"reader"},"sessions_revoked":2,"vaults":[3,4]}
            """))
        let said = Dictionary(uniqueKeysWithValues: entry.details.map { ($0.label, $0.value) })
        #expect(said.count == 10)
        #expect(said["Assurance level"] == "2" && said["Device"] == "41234" && said["Note"] == "No" && said["Reason"] == "None")
        #expect(said["Good for"] == "15 min" && said["From · Role"] == "reader" && said["Sessions revoked"] == "2" && said["Vaults"] == "3, 4")
        #expect(said["Bytes"] == ByteSize.text(1_000_000, locale: Self.locale) && said["Cooldown until"]?.contains("2027") == true)
    }

    /// Worth: the server writes no secret into the trail; if one ever gets there, this page doesn't show it, in any field.
    @Test func aSecretsValueIsNeverShown() {
        let entry = Self.entry(Self.event(1, "x", "[x] cooper set password=hunter2 and api_token: kept, Bearer abcdefgh12345",
                                          details: #"{"new_password":"hunter2","a":{"secret":{"v":"hunter2"}},"list":[{"token":"hunter2"}],"url":"https://h/?token=hunter2","tokens":2,"otp":123456}"#))
        let shown = ([entry.sentence, entry.recorded] + entry.details.map(\.value)).joined(separator: "\n")
        #expect(!shown.contains("hunter2") && !shown.contains("abcdefgh12345") && !shown.contains("123456") && !shown.contains("123,456"))
        #expect(entry.details.first { $0.id == "tokens" }?.value == "2")
    }

    @Test func leadsToWhatItNames() {
        let finding = Self.entry(Self.event(1, "health.finding.silence", "[health] cooper silenced system.fuse.x", details: #"{"class":"system.fuse.x"}"#))
        #expect(finding.finding == HealthFindings.key("system.fuse.x", ""))
        let reset = Self.entry(Self.event(1, "auth.password.reset", "[auth] the password of maya was reset", details: #"{"user_id":3,"vault_id":3}"#))
        #expect(reset.subjectID == 3 && reset.personID == 11 && reset.vaultID == 3 && reset.vault == "Offsite Backup" && reset.finding == nil)
        #expect(reset.details.map(\.value) == ["maya (number 3)", "Offsite Backup (number 3)"])
        #expect(Self.entry(Self.event(details: #"{"user_id":11}"#)).subjectID == nil)
    }

    @Test func outcomesAndKindsKeepWhatANewerServerSays() {
        #expect(["success", "failure", "denied", "info", "half_done"].map { AuditOutcome($0).title } == ["Succeeded", "Failed", "Refused", "Noted", "Half done"])
        #expect(AuditKind.of(action: "auth.login.success").title == "Sign-in and identity" && AuditKind.of(action: "audit").prefix == "audit.")
        #expect(AuditKind.of(action: "brand.new") == .other && Set(AuditKind.all.map(\.prefix)).count == AuditKind.all.count)
    }

    @Test func searchesForEveryWord() {
        let entry = Self.entry(Self.event(1, "fs.move", "[fs] cooper moved entry 4127 in vault 3", origin: "device 3f9a1c2e5b7d0a46"))
        #expect(entry.has(["cooper", "offsite"]) && entry.has(["macbook"]) && entry.has(["fs.move"]) && entry.has([]))
        #expect(!entry.has(["cooper", "maya"]))
    }

    @Test func timesAreNearOrDated() {
        func when(_ ago: TimeInterval) -> String {
            AuditWords.when(Self.noon.addingTimeInterval(-ago), now: Self.noon, calendar: Self.calendar, locale: Self.locale).replacing("\u{202F}", with: " ")
        }
        #expect(when(60) == "Today, 11:59 AM" && when(86_400) == "Yesterday, 12:00 PM")
        let second = AuditWords.moment(Self.noon.addingTimeInterval(-3_535), locale: Self.locale, calendar: Self.calendar).replacing("\u{202F}", with: " ")
        #expect(second.contains("11:01:05 AM"))
        #expect(!when(5 * 86_400).contains("Today") && when(900 * 86_400).contains("20"))
    }

    // MARK: The check

    static func answer(ok: Bool = true, checked: Int64 = 12_431, broken: Int64? = nil, problem: String = "", valid: Int64 = 42, unsigned: Int64 = 3,
                       heads: [String] = []) -> WsModel.AuditVerification {
        .init(ok: ok, eventsChecked: checked, firstSeq: 1, lastSeq: checked, brokenAt: broken, problem: problem, headsValid: valid,
              headsInvalid: Int64(heads.count), unsignedEvents: unsigned, headProblems: heads)
    }

    @Test func aWholeTrailIsOneCalmLine() {
        let verdict = AuditVerdict(Self.answer(), locale: Self.locale)
        #expect(verdict.isIntact && verdict.title == "The trail is intact" && verdict.problems.isEmpty)
        #expect(verdict.text == "12,431 entries checked · 42 signatures valid · 3 not signed yet")
        #expect(AuditVerdict(Self.answer(checked: 0, valid: 0, unsigned: 0), locale: Self.locale).title == "There is nothing to check yet")
    }

    @Test func aBrokenOneSaysWhereAndNeverReadsAsIntact() {
        let verdict = AuditVerdict(Self.answer(ok: false, broken: 1204, problem: "hash mismatch", heads: ["head at event 1300: signature invalid"]), locale: Self.locale)
        #expect(!verdict.isIntact && verdict.title == "The trail was changed or damaged")
        #expect(verdict.problems == ["Entry 1204 is the first that fails: hash mismatch. Nothing after it was checked.", "Signature at entry 1300: signature invalid"])
        #expect(AuditVerdict(Self.answer(ok: false)).problems == ["The server gave no reason."])
    }
}

@Suite struct AuditFilterTests {
    static let calendar = AuditEntryTests.calendar
    static let noon = AuditEntryTests.noon
    static func micros(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) * 1_000_000 }

    @Test func withoutAFilterOnlyThePageSizeIsSent() {
        #expect(AuditFilter().request() == .init(limit: 100) && !AuditFilter().isNarrowed)
    }

    @Test func everyFilterIsTheServers() {
        var filter = AuditFilter()
        (filter.person, filter.vault, filter.outcome) = (11, 3, .denied)
        filter.kind = .of(action: "fs.move")
        filter.setPeriod(.week, now: Self.noon)
        let request = filter.request(before: 900, calendar: Self.calendar)
        #expect(request == .init(beforeSeq: .value(900), sinceUs: .value(Self.micros(Self.noon) - 7 * 86_400 * 1_000_000), action: .value("fs."), actorID: .value(11),
                                 vaultID: .value(3), outcome: .value(.denied), limit: 100))
        #expect(filter.isNarrowed)
        filter.clear()
        #expect(filter == AuditFilter())
    }

    @Test func chosenDaysAreWholeAndInEitherOrder() {
        let day = Self.calendar.startOfDay(for: Self.noon), before = Self.noon.addingTimeInterval(-2 * 86_400)
        for period in [AuditPeriod.days(before, Self.noon), .days(Self.noon, before)] {
            var filter = AuditFilter()
            filter.setPeriod(period)
            let request = filter.export(calendar: Self.calendar)
            #expect(request.sinceUs == .value(Self.micros(Self.calendar.startOfDay(for: before))) && request.untilUs == .value(Self.micros(day.addingTimeInterval(86_400))))
        }
    }

    @Test func theStartOfAnActionIsAskedForAndWordsAreNot() {
        var filter = AuditFilter()
        filter.kind = .of(action: "fs.move")
        filter.search = " Auth.Login "
        #expect(filter.request().action == .value("auth.login") && filter.words.isEmpty && filter.isNarrowed)
        for text in ["cooper laptop", "192.168.1.4", "cooper.larson", "fs", "."] {
            filter.search = text
            #expect(filter.code == nil && filter.request().action == .value("fs."), "\(text)")
        }
        filter.search = "Cooper  laptop"
        #expect(filter.words == ["cooper", "laptop"])
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct AuditTrailPagingTests {
    /// A server with entries 1 to `count`, which grows when told to.
    private func trail(_ count: Int64) -> (AuditTrail, ScriptedNode, Shared<Int64>) {
        let node = ScriptedNode(), newest = Shared(count)
        node.answer("audit.list") { payload in
            let limit = payload["limit"]?.integerValue ?? 100, before = payload["before_seq"]?.integerValue ?? newest.value + 1
            let seqs = stride(from: before - 1, to: max(before - 1 - limit, 0), by: -1)
            let events: [JSONValue] = seqs.map { seq in
                ["seq": .integer(seq), "occurred_us": .integer(seq), "occurred_at": "", "level": "info", "action": "fs.move", "outcome": "success", "actor_id": 11,
                 "actor": "cooper", "origin": "", "vault_id": .null, "entry_id": .null, "message": "", "details": "{}", "prev_hash": "", "hash": ""]
            }
            return .ok(["events": .array(events), "next_before": events.count == Int(limit) && before - limit > 1 ? .integer(before - limit) : .null])
        }
        return (AuditTrail(NodeQueries(transport: node)), node, newest)
    }

    private func read(_ trail: AuditTrail) async {
        await trail.newest.refresh()
        trail.absorb()
    }

    @Test func loadsAPageAtATimeUntilTheStart() async {
        let (trail, node, _) = trail(250)
        #expect(node.count(of: "audit.list") == 0 && !trail.isCurrent)
        await read(trail)
        #expect(trail.events.count == 100 && trail.hasOlder)
        // Far from the end nothing is fetched; near it the next page is.
        await trail.reached(250)
        #expect(node.count(of: "audit.list") == 1)
        await trail.reached(152)
        #expect(trail.events.map(\.seq) == Array((51...250).reversed()) && node.payloads(of: "audit.list").last?["before_seq"] == 151)
        await trail.loadOlder()
        #expect(trail.events.count == 250 && !trail.hasOlder)
        await trail.loadOlder()
        #expect(node.count(of: "audit.list") == 3)
    }

    /// Worth: reading the newest page again keeps what was loaded below it, and never leaves a gap unsaid.
    @Test func newEntriesComeOnTopAndAGapStartsOver() async {
        let (trail, _, newest) = trail(250)
        await read(trail)
        await trail.loadOlder()
        newest.value = 260
        await read(trail)
        #expect(trail.events.map(\.seq) == Array((51...260).reversed()) && trail.hasOlder)
        newest.value = 900
        await read(trail)
        #expect(trail.events.map(\.seq) == Array((801...900).reversed()))
    }

    @Test func wordsDoNotFetchTheWholeTrailAndNeitherDoesAnError() async {
        let (trail, node, _) = trail(250)
        await read(trail)
        trail.filter.search = "maya"
        #expect(trail.isCurrent)
        await trail.reached(151)
        #expect(node.count(of: "audit.list") == 1)
        trail.filter.search = ""
        node.answer("audit.list") { _ in .refuse("No.", code: "denied") }
        await trail.reached(151)
        #expect(trail.olderError == .denied("No.") && trail.events.count == 100)
        await trail.reached(151)
        #expect(node.count(of: "audit.list") == 2)
        await trail.loadOlder()
        #expect(node.count(of: "audit.list") == 3)
    }

    /// Worth: an older page that arrives after the filter changed would put other people's entries into the new list.
    @Test func aLatePageOfAnEarlierFilterIsDropped() async {
        let (trail, node, _) = trail(250)
        await read(trail)
        let gate = Beacon()
        node.answer("audit.list", gate: gate) { _ in .refuse("Late.", code: "error") }
        let received = node.received("audit.list", count: 2)
        let late = Task { await trail.loadOlder() }
        _ = await received.wait()
        trail.filter.person = 3
        #expect(!trail.isCurrent && !trail.hasOlder && !trail.isLoadingOlder && trail.events.count == 100)
        gate.fire()
        await late.value
        #expect(trail.olderError == nil && !trail.isLoadingOlder)
    }

    @Test func checkingIsAskedForOnceAndOnlyWhenAsked() async {
        let (trail, node, _) = trail(5)
        node.answer("audit.verify") { _ in
            .ok(["verification": ["ok": true, "events_checked": 5, "first_seq": 1, "last_seq": 5, "anchor_seq": .null, "broken_at": .null, "problem": "", "heads_valid": 1,
                                  "heads_invalid": 0, "last_signed_seq": 5, "unsigned_events": 0, "head_problems": []]])
        }
        await read(trail)
        #expect(node.count(of: "audit.verify") == 0 && trail.check.updatedAt == nil)
        await trail.check.refresh()
        #expect(trail.check.value?.verification.ok == true && trail.check.updatedAt != nil)
    }
}
