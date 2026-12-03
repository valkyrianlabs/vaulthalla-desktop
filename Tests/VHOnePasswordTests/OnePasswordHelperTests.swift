import Foundation
import Testing
import VHCore
@testable import VHOnePassword

/// The Swift client against the in-memory helper (FakeHelper.swift): the request lines it writes, the responses it
/// decodes, and how it restarts, gives up and times out. Time is the fake's clock; nothing here launches a process.
@Suite struct OnePasswordHelperTests {
    struct Empty: Decodable, Sendable {}
    struct Noisy: Decodable, Sendable { let noisy: Bool }
    struct Slept: Decodable, Sendable { let slept_ms: Int }

    private static let vaultResult = #"{"vault_id":"opv1","title":"Vaulthalla","created":true}"#

    /// A fake helper that answers `vault.ensure`, and a client using it.
    private static func make(
        requestTimeout: Duration = .seconds(120), maxConsecutiveCrashes: Int = 3
    ) -> (FakeHelperHost, OnePasswordHelper) {
        let host = FakeHelperHost()
        host.on("vault.ensure") { _ in .result(vaultResult) }
        return (host, host.client(requestTimeout: requestTimeout, maxConsecutiveCrashes: maxConsecutiveCrashes))
    }

    private static func b64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }
    private static func bytes(_ secret: SecretBytes) -> [UInt8] { secret.withUnsafeBytes { Array($0) } }

    private static let attestation = KeyAttestation(keyID: 7, signature: String(repeating: "A", count: 86) + "==")
    private static let attestationJSON = #"{"key_id":7,"signature":"\#(String(repeating: "A", count: 86))=="}"#

    // MARK: - Requests and results

    /// Worth: catches a renamed param or result field on account.check, vault.ensure or items.list (the helper decodes strictly and refuses unknown fields).
    @Test func simpleOpsSendTheirParamsAndDecodeTheirResults() async throws {
        let (host, helper) = Self.make()
        host.on("vault.ensure") { _ in .result(#"{"vault_id":"opv1","title":"Keys","created":false}"#) }
        host.on("items.list") { _ in
            .result(#"""
            {"items":[{"item_id":"i1","vault_id":"opv1","title":"Vaulthalla · Photos · Home Lab","node_id":"node-1",
            "node_name":"Home Lab","vault_uuid":"42","vault_name":"Photos","current_version":2,"key_check":"c2",
            "versions":[{"version":2,"key_check":"c2","state":"current"},{"version":1,"key_check":"c1","state":"needed"}],
            "issues":[]}]}
            """#.replacingOccurrences(of: "\n", with: ""))
        }

        #expect(try await helper.checkAccount("Cooper") == OnePasswordAccountStatus(account: "Cooper", connected: true, vaultCount: 1))
        #expect(try await helper.ensureVault(title: "Keys") == OnePasswordVault(id: "opv1", title: "Keys", created: false))
        _ = try await helper.ensureVault()
        let items = try await helper.listItems(onePasswordVaultID: "opv1")
        #expect(items.map(\.itemID) == ["i1"])
        #expect(items.first?.versions == [
            StoredKeyVersion(version: 2, keyCheck: "c2", state: .current),
            StoredKeyVersion(version: 1, keyCheck: "c1", state: .needed),
        ])

        let sent = try #require(host.connections.first).requests
        #expect(sent.map { $0.op ?? "" } == ["account.check", "vault.ensure", "vault.ensure", "items.list"])
        #expect(sent.map { Set($0.params.keys) } == [["account"], ["title"], ["title"], ["vault_id"]])
        #expect(sent[0].params["account"] as? String == "Cooper")
        #expect(sent[1].params["title"] as? String == "Keys" && sent[2].params["title"] as? String == "Vaulthalla")
        #expect(sent[3].params["vault_id"] as? String == "opv1")
        #expect(sent.map { jsonInt($0.object?["id"]) } == [1, 2, 3, 4], "ids are numbers, one per request")
    }

    /// Worth: catches an upsert request that names a field differently, sends a key other than as standard base64, writes `needed` as something other than a JSON bool, or drops an attestation; and an outcome field decoded wrongly.
    @Test func upsertWritesEveryVersionAndDecodesTheOutcome() async throws {
        let (host, helper) = Self.make()
        host.on("item.upsert") { _ in
            .result(#"{"item_id":"item1","vault_id":"opv1","created":true,"written":true,"current_version":2,"key_check":"c2","stored_versions":[{"version":2,"key_check":"c2","state":"current","attestation":\#(Self.attestationJSON)},{"version":1,"key_check":"c1","state":"needed"}],"updated_at":"2026-10-20T12:00:00Z"}"#)
        }
        let k2 = [UInt8](0..<32), k1 = [UInt8](repeating: 0xFB, count: 32)
        try await helper.checkAccount("Cooper")
        let outcome = try await helper.upsert(BackupUpsert(
            onePasswordVaultID: "opv1", nodeID: "node-1", nodeName: "Home \"Lab\"", vaultUUID: "42", vaultName: "Photos",
            currentVersion: 2, versions: [
                KeyVersion(version: 2, key: SecretBytes(k2), keyCheck: "c2", needed: true, attestation: Self.attestation),
                KeyVersion(version: 1, key: SecretBytes(k1), keyCheck: "c1", needed: false),
            ]))
        #expect(outcome == BackupUpsertOutcome(
            itemID: "item1", onePasswordVaultID: "opv1", created: true, written: true, currentVersion: 2, keyCheck: "c2",
            storedVersions: [
                StoredKeyVersion(version: 2, keyCheck: "c2", state: .current, attestation: Self.attestation),
                StoredKeyVersion(version: 1, keyCheck: "c1", state: .needed),
            ],
            updatedAt: Date(timeIntervalSince1970: 1_792_497_600)))

        let params = try #require(host.requests("item.upsert").first).params
        #expect(Set(params.keys) == ["vault_id", "node_id", "node_name", "vault_uuid", "vault_name", "current_version", "versions"])
        #expect(params["vault_id"] as? String == "opv1" && params["node_id"] as? String == "node-1")
        #expect(params["node_name"] as? String == "Home \"Lab\"" && params["vault_uuid"] as? String == "42")
        #expect(params["vault_name"] as? String == "Photos" && jsonInt(params["current_version"]) == 2)
        let versions = try #require(params["versions"] as? [[String: Any]])
        #expect(versions.count == 2)
        #expect(Set(versions[0].keys) == ["version", "key_b64", "key_check", "needed", "attestation"])
        #expect(Set(versions[1].keys) == ["version", "key_b64", "key_check", "needed"])
        #expect(versions.map { jsonInt($0["version"]) } == [2, 1])
        #expect(versions.map { $0["key_b64"] as? String } == [Self.b64(k2), Self.b64(k1)])
        #expect(versions.map { $0["key_check"] as? String } == ["c2", "c1"])
        #expect(versions.map { jsonBool($0["needed"]) } == [true, false])
        let attestation = try #require(versions[0]["attestation"] as? [String: Any])
        #expect(jsonInt(attestation["key_id"]) == 7 && attestation["signature"] as? String == Self.attestation.signature)
    }

    /// Worth: catches item.attest carrying a key or a misnamed field, and its outcome (stored/kept) decoded wrongly.
    @Test func attestSendsMetadataOnlyAndDecodesTheOutcome() async throws {
        let (host, helper) = Self.make()
        host.on("item.attest") { _ in
            .result(#"{"item_id":"item1","vault_id":"opv1","written":true,"stored":[2],"kept":[1],"stored_versions":[{"version":2,"key_check":"c2","state":"current","attestation":\#(Self.attestationJSON)},{"version":1,"key_check":"c1","state":"needed","attestation":\#(Self.attestationJSON)}]}"#)
        }
        try await helper.checkAccount("Cooper")
        let outcome = try await helper.attest(AttestationUpdate(
            onePasswordVaultID: "opv1", itemID: "item1", nodeID: "node-1", vaultUUID: "42",
            versions: [.init(version: 2, keyCheck: "c2", attestation: Self.attestation)]))
        #expect(outcome == AttestationUpdateOutcome(
            itemID: "item1", onePasswordVaultID: "opv1", written: true, stored: [2], kept: [1],
            storedVersions: [
                StoredKeyVersion(version: 2, keyCheck: "c2", state: .current, attestation: Self.attestation),
                StoredKeyVersion(version: 1, keyCheck: "c1", state: .needed, attestation: Self.attestation),
            ]))

        let request = try #require(host.requests("item.attest").first)
        #expect(!request.text.contains("key_b64"))
        #expect(Set(request.params.keys) == ["vault_id", "item_id", "node_id", "vault_uuid", "versions"])
        let version = try #require((request.params["versions"] as? [[String: Any]])?.first)
        #expect(Set(version.keys) == ["version", "key_check", "attestation"])
        #expect(jsonInt(version["version"]) == 2 && version["key_check"] as? String == "c2")
        let attestation = try #require(version["attestation"] as? [String: Any])
        #expect(jsonInt(attestation["key_id"]) == 7 && attestation["signature"] as? String == Self.attestation.signature)
    }

    /// Worth: catches revealed keys attached to the wrong versions, a retired version reported as needed, or the `versions` filter sent when it should be absent (absent means all).
    @Test func revealLiftsEachKeyOntoItsVersion() async throws {
        let (host, helper) = Self.make()
        let k3 = [UInt8](repeating: 3, count: 32), k1 = [UInt8](0..<17)
        host.on("item.reveal") { _ in
            .result(#"{"item_id":"item1","vault_id":"opv1","node_id":"node-1","vault_uuid":"42","current_version":3,"versions":[{"version":3,"key_check":"c3","state":"current","attestation":\#(Self.attestationJSON),"key_b64":"\#(Self.b64(k3))"},{"version":1,"key_check":"c1","state":"retired","key_b64":"\#(Self.b64(k1))"}]}"#)
        }
        try await helper.checkAccount("Cooper")
        let revealed = try await helper.reveal(onePasswordVaultID: "opv1", itemID: "item1", versions: [3, 1])
        #expect(revealed.itemID == "item1" && revealed.onePasswordVaultID == "opv1" && revealed.nodeID == "node-1")
        #expect(revealed.vaultUUID == "42" && revealed.currentVersion == 3)
        #expect(revealed.versions.map(\.version) == [3, 1])
        #expect(revealed.versions.map { Self.bytes($0.key) } == [k3, k1])
        #expect(revealed.versions.map(\.keyCheck) == ["c3", "c1"])
        #expect(revealed.versions.map(\.needed) == [true, false], "a retired version isn't needed")
        #expect(revealed.versions.map(\.attestation) == [Self.attestation, nil])
        _ = try await helper.reveal(onePasswordVaultID: "opv1", itemID: "item1")

        let sent = host.requests("item.reveal").map(\.params)
        #expect(sent.map { Set($0.keys) } == [["vault_id", "item_id", "versions"], ["vault_id", "item_id"]])
        #expect((sent[0]["versions"] as? [Any])?.map { jsonInt($0) } == [3, 1])
        #expect(sent[0]["vault_id"] as? String == "opv1" && sent[0]["item_id"] as? String == "item1")
    }

    /// Worth: catches a reveal that hands back fewer keys than versions (a key silently missing from a restore).
    @Test func revealWithAVersionMissingItsKeyIsAProtocolViolation() async throws {
        let (host, helper) = Self.make()
        host.on("item.reveal") { _ in
            .result(#"{"item_id":"item1","vault_id":"opv1","node_id":"node-1","vault_uuid":"42","current_version":2,"versions":[{"version":2,"key_check":"c2","state":"current","key_b64":"\#(Self.b64([1, 2, 3]))"},{"version":1,"key_check":"c1","state":"needed"}]}"#)
        }
        try await helper.checkAccount("Cooper")
        await #expect(throws: OnePasswordHelperError.protocolViolation("reveal: 1 keys for 2 versions")) {
            _ = try await helper.reveal(onePasswordVaultID: "opv1", itemID: "item1")
        }
    }

    // MARK: - Errors and framing

    /// Worth: catches a refusal losing its code, message, hint or detail on the way to the UI, or a newer helper's unknown code failing to decode.
    @Test func refusalsDecodeIntoTypedErrors() async throws {
        let (host, helper) = Self.make()
        host.on("item.upsert") { _ in
            .refuse(code: "version_conflict", message: "v1 is stored with another key", hint: "Restore first.", detail: "1Password said no")
        }
        host.on("items.list") { _ in .refuse(code: "brand_new_code", message: "something new") }
        try await helper.checkAccount("Cooper")
        await #expect(throws: OnePasswordHelperError.refused(
            code: .versionConflict, message: "v1 is stored with another key", hint: "Restore first.", detail: "1Password said no"
        )) {
            _ = try await helper.upsert(BackupUpsert(
                onePasswordVaultID: "opv1", nodeID: "n", nodeName: "N", vaultUUID: "42", vaultName: "V", currentVersion: 1,
                versions: [KeyVersion(version: 1, key: SecretBytes([1]), keyCheck: "c1", needed: true)]))
        }
        await #expect(throws: OnePasswordHelperError.refused(
            code: HelperErrorCode(rawValue: "brand_new_code"), message: "something new", hint: nil, detail: nil
        )) { _ = try await helper.listItems(onePasswordVaultID: "opv1") }
    }

    /// Worth: catches the client hanging or mis-assigning an answer when the helper couldn't parse a request and replied with `"id": null`.
    @Test func aNullIDAnswersTheRequestInFlight() async throws {
        let (host, helper) = Self.make()
        try await helper.checkAccount("Cooper")
        let error = await #expect(throws: OnePasswordHelperError.self) {
            _ = try await helper.send(op: "vault.ensure", as: Empty.self) { w in w.key("title") } // {"title":}
        }
        #expect(error?.code == .badRequest, "got \(String(describing: error))")
        #expect(try await helper.ensureVault().id == "opv1", "the stream recovers")
        #expect(host.connections.count == 1)
    }

    /// Worth: catches the client failing (or answering the wrong request) on lines it can't route: another id, a string id, non-JSON.
    @Test func linesItCannotRouteAreIgnored() async throws {
        let (_, helper) = Self.make()
        let noisy = try await helper.send(op: "fake.noise", as: Noisy.self)
        #expect(noisy.noisy)
    }

    /// Worth: catches a malformed answer (no result, wrong shape, oversize line, bad key encoding) hanging the request or killing the helper instead of failing just that request.
    @Test func answersThatBreakTheProtocolFailOnlyTheirRequest() async throws {
        let (host, helper) = Self.make()
        try await helper.checkAccount("Cooper")
        let cases: [(FakeReply, OnePasswordHelperError)] = [
            (.envelope(#""ok":true}"#), .protocolViolation("items.list: response without result or error")),
            (.result(#"{"items":"nope"}"#), .protocolViolation("items.list: undecodable response")),
            (.oversize, .protocolViolation("response too large")),
            (.result(#"{"key_b64":"not base64!"}"#), .protocolViolation("malformed key in response")),
        ]
        for (reply, expected) in cases {
            host.on("items.list") { _ in reply }
            await #expect(throws: expected) { _ = try await helper.listItems(onePasswordVaultID: "opv1") }
            #expect(try await helper.ensureVault().id == "opv1", "the same helper keeps answering")
        }
        #expect(host.connections.count == 1)
    }

    // MARK: - Lifecycle

    /// Worth: catches a crash not surfacing as `.exited(status)`, or the restarted helper not being re-authorized (every later op would fail with no_session).
    @Test func restartsAfterACrashAndReauthorizes() async throws {
        let (host, helper) = Self.make()
        try await helper.checkAccount("Cooper")
        _ = try await helper.ensureVault()
        await #expect(throws: OnePasswordHelperError.exited(status: 70)) {
            _ = try await helper.send(op: "fake.crash", as: Empty.self) { w in w.field("code", 70) }
        }
        _ = try await helper.ensureVault() // no explicit account.check: the client re-runs it

        let connections = host.connections
        #expect(connections.count == 2)
        #expect(connections[0].exitStatus == 70 && !connections[0].wasTerminated)
        #expect(connections[1].ops == ["account.check", "vault.ensure"])
        #expect(connections[1].accounts == ["Cooper"])
    }

    /// Worth: catches a helper that keeps crashing being relaunched forever, the loop not lifting on `resetFailures()`, or an answer between crashes not resetting the count.
    @Test func stopsRestartingInACrashLoop() async throws {
        let (host, helper) = Self.make(maxConsecutiveCrashes: 2)
        for _ in 0..<2 {
            await #expect(throws: OnePasswordHelperError.self) { _ = try await helper.send(op: "fake.crash", as: Empty.self) }
        }
        await #expect(throws: OnePasswordHelperError.crashLoop) { try await helper.checkAccount("Cooper") }
        #expect(host.connections.count == 2, "no launch while in a crash loop")
        await helper.resetFailures()
        try await helper.checkAccount("Cooper")

        // Crashes separated by an answer (the re-authorization of the new helper) aren't consecutive.
        await #expect(throws: OnePasswordHelperError.self) { _ = try await helper.send(op: "fake.crash", as: Empty.self) }
        _ = try await helper.ensureVault()
        await #expect(throws: OnePasswordHelperError.self) { _ = try await helper.send(op: "fake.crash", as: Empty.self) }
        _ = try await helper.ensureVault()
        #expect(host.connections.count == 5)
    }

    /// Worth: catches a request that never times out (the app waits forever behind an unanswered 1Password prompt), one that times out early, a stuck helper left running, or the next request reusing it.
    @Test func timesOutAndStartsAFreshHelper() async throws {
        let (host, helper) = Self.make(requestTimeout: .seconds(30))
        try await helper.checkAccount("Cooper")
        let slept = try await helper.send(op: "fake.sleep", as: Slept.self) { w in w.field("ms", 29_999) }
        #expect(slept.slept_ms == 29_999, "an answer just inside the timeout counts")

        await #expect(throws: OnePasswordHelperError.timeout(op: "fake.hang")) {
            _ = try await helper.send(op: "fake.hang", as: Empty.self) { w in w.field("ms", 30_000) }
        }
        let stuck = try #require(host.connections.first)
        #expect(stuck.wasTerminated, "the stuck helper is terminated")

        _ = try await helper.ensureVault()
        #expect(host.connections.count == 2)
        #expect(host.connections.last?.ops == ["account.check", "vault.ensure"])

        // A per-request timeout overrides the configured one.
        await #expect(throws: OnePasswordHelperError.timeout(op: "fake.hang")) {
            _ = try await helper.send(op: "fake.hang", as: Empty.self, timeout: .milliseconds(400)) { w in w.field("ms", 400) }
        }
        #expect(host.connections.count == 2 && host.connections[1].wasTerminated)
    }

    /// Worth: catches two requests on the wire at once (the helper is sequential; interleaved requests would get each other's answers).
    @Test func concurrentRequestsAreSerialized() async throws {
        let (host, helper) = Self.make()
        try await helper.checkAccount("Cooper")
        let connection = try #require(host.connections.first)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { _ = try await helper.send(op: "fake.hold", as: Empty.self) }
            }
            for n in 1...4 {
                guard await eventually({ connection.heldCount >= 1 }) else {
                    Issue.record("request \(n) never reached the helper")
                    await helper.close() // fails the rest instead of waiting for them
                    break
                }
                connection.releaseHeld()
            }
            try await group.waitForAll()
        }
        #expect(connection.overlaps == 0)
        #expect(connection.ops.filter { $0 == "fake.hold" }.count == 4)
    }

    /// Worth: catches a second account being sent to a helper bound to the first (1Password's SDK serves one account per process), or a needless restart for the same account.
    @Test func accountSwitchRestartsTheHelper() async throws {
        let (host, helper) = Self.make()
        try await helper.checkAccount("Personal")
        try await helper.checkAccount("Personal")
        #expect(host.connections.count == 1)
        try await helper.checkAccount("Work")
        let connections = host.connections
        #expect(connections.count == 2)
        #expect(connections[0].wasTerminated && connections[0].accounts == ["Personal", "Personal"])
        #expect(connections[1].accounts == ["Work"])
    }

    /// Worth: catches `close()` leaving the helper running, the request in flight hanging, or a later request relaunching it.
    @Test func closeStopsTheHelperAndFailsTheRequestInFlight() async throws {
        let (host, helper) = Self.make()
        try await helper.checkAccount("Cooper")
        let connection = try #require(host.connections.first)
        let inFlight = Task { try await helper.send(op: "fake.hold", as: Empty.self) }
        #expect(await eventually { connection.heldCount == 1 })
        await helper.close()
        await #expect(throws: OnePasswordHelperError.closed) { _ = try await inFlight.value }
        #expect(connection.wasTerminated)
        await #expect(throws: OnePasswordHelperError.closed) { try await helper.checkAccount("Cooper") }
        #expect(host.connections.count == 1)
    }

    /// Worth: catches an orphaned helper process when the app drops the client without calling close().
    @Test func releasingTheClientTerminatesTheHelper() async throws {
        let host = FakeHelperHost()
        var helper: OnePasswordHelper? = host.client()
        try await helper?.checkAccount("Cooper")
        let connection = try #require(host.connections.first)
        helper = nil
        #expect(helper == nil)
        #expect(await eventually { connection.wasTerminated })
    }

    /// Worth: catches the app's own environment (tokens, DYLD_* variables) leaking into the helper process.
    @Test func theHelperGetsAMinimalEnvironment() async throws {
        let (host, helper) = Self.make()
        try await helper.checkAccount("Cooper")
        let environment = try #require(host.connections.first).environment
        #expect(Set(environment.keys).isSubset(of: ["PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME", "VH_OP_FAKE"]))
        #expect(environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin" && environment["VH_OP_FAKE"] == "1")
    }

    /// Worth: catches a helper missing from the app bundle crashing or hanging instead of failing with `.launchFailed` (the real launcher; nothing starts).
    @Test func missingExecutableFailsToLaunch() async {
        let helper = OnePasswordHelper(configuration: .init(executableURL: URL(filePath: "/nonexistent/vaulthalla-1password")))
        let error = await #expect(throws: OnePasswordHelperError.self) { try await helper.checkAccount("Cooper") }
        guard case .launchFailed? = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }
}
