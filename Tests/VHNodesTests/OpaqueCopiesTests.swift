import Foundation
import Testing
import VHContract
import VHTransport
@testable import VHNodes

/// Opaque copies (vaulthalla-server #554): which rows are listed and what they read as, which action each offers, which
/// vaults and servers an offer may name, the payloads the views send and the console's sentences for typed refusals.
/// Ported from the web console's `opaque/model.test.ts`; the daemon authorizes and records, these stay on the client's
/// own decisions.
@Suite struct OpaqueCopiesTests {
    private static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func row(_ id: Int64 = 4, side: OpaqueCopy.Side = .core, state: OpaqueCopy.State = .offered,
                            peerID: Int64 = 2, peerName: String? = "vps", vaultID: Int64? = 3, told: Bool = true,
                            removeCopy: Bool? = nil, publish: OpaqueCopy.Publish? = nil) -> OpaqueCopy {
        OpaqueCopy(id: id, side: side, state: state, peerID: peerID, peerName: peerName, vaultID: vaultID,
                   displayName: "Finance", sizeBytes: 4096, retention: 5,
                   ownerKeyFingerprint: String(repeating: "a", count: 64), told: told, removeCopy: removeCopy,
                   publish: publish)
    }

    private static func publish(_ state: OpaqueCopy.Publish.State = .current, reason: String? = nil,
                                detail: String? = nil, generation: Int64? = 3, incompleteThrough: Int64? = nil,
                                nextAttemptAt: Int64? = nil, attempts: Int64 = 0) -> OpaqueCopy.Publish {
        OpaqueCopy.Publish(state: state, reason: reason, detail: detail, generation: generation, chainGeneration: 3,
                           publishedAt: 1_800_000_100, objectsSent: 12, bytesSent: 4096,
                           incompleteThrough: incompleteThrough, nextAttemptAt: nextAttemptAt, attempts: attempts)
    }

    private static func peer(_ id: Int64 = 2, revoked: Bool = false, connected: Bool = true,
                             features: [String]? = ["opaque_copy"]) -> OpaqueCopies.OfferPeer {
        .init(id: id, name: "vps", revoked: revoked, connected: connected, features: features)
    }

    private static func mirror(_ vaultID: Int64 = 3, role: MirrorRole = .core, peerID: Int64? = 2,
                               start: MirroredVault.Start? = nil) -> MirroredVault {
        MirroredVault(vaultID: vaultID, vaultName: "V\(vaultID)", role: role,
                      peer: peerID.map { .init(id: $0, nodeID: "n", name: "vps", revoked: false) }, start: start)
    }

    // MARK: Rows

    /// Worth: a row tells which server holds what; "held by" on an offer nobody accepted would claim a copy exists.
    @Test func theSideReadsAsWhoHoldsWhat() {
        #expect(OpaqueCopies.sideSentence(Self.row()) == "offered to vps")
        #expect(OpaqueCopies.sideSentence(Self.row(state: .linked)) == "held by vps")
        #expect(OpaqueCopies.sideSentence(Self.row(state: .ending)) == "held by vps")
        #expect(OpaqueCopies.sideSentence(Self.row(side: .host, state: .pending)) == "offered by vps")
        #expect(OpaqueCopies.sideSentence(Self.row(side: .host, state: .linked)) == "held here for vps")
        #expect(OpaqueCopies.sideSentence(Self.row(side: .host, state: .ended)) == "held here for vps")
        #expect(OpaqueCopies.sideSentence(Self.row(peerName: nil)) == "offered to A linked server")
    }

    /// Worth: the page lists the open rows and the kept copies an operator must still remove, newest first, and drops
    /// finished ones (a kept copy vanishing would hide ciphertext still on the server).
    @Test func thePageListsOpenRowsAndKeptCopiesNewestFirst() {
        let rows = [Self.row(1), Self.row(3, state: .cancelled), Self.row(2, state: .linked),
                    Self.row(5, side: .host, state: .ended), Self.row(6, state: .ended), Self.row(7, state: .ending),
                    Self.row(8, side: .host, state: .removed), Self.row(9, side: .host, state: .pending)]
        #expect(OpaqueCopies.open(rows).map(\.id) == [9, 7, 5, 2, 1])
        #expect(OpaqueCopies.waitingHere(rows).map(\.id) == [9])
        #expect(OpaqueCopies.others(rows).map(\.id) == [7, 5, 2, 1])
    }

    /// Worth: each state reads in the console's words, an unknown one as itself and never green, and a state the
    /// other server hasn't heard of says so.
    @Test func statesReadInTheConsolesWords() {
        #expect(OpaqueCopies.stateText(.offered).label == "Waiting for the other server")
        #expect(OpaqueCopies.stateText(.pending).label == "Waiting for you" && OpaqueCopies.stateText(.pending).tone == .warn)
        #expect(OpaqueCopies.stateText(.linked).label == "Linked" && OpaqueCopies.stateText(.linked).tone == .ok)
        #expect(OpaqueCopies.stateText(.failed).tone == .danger)
        #expect(OpaqueCopies.stateText(.other("paused")).label == "paused" && OpaqueCopies.stateText(.other("paused")).tone == .unknown)
        #expect(OpaqueCopies.stateLabel(Self.row(state: .ending, told: false)) == "Ending · not told yet")
        #expect(OpaqueCopies.stateLabel(Self.row(state: .linked)) == "Linked")
    }

    /// Worth: an ending or kept copy says what becomes of the ciphertext there; the wrong one misstates a deletion.
    @Test func anEndedCopySaysWhatBecomesOfIt() {
        #expect(OpaqueCopies.endNote(Self.row(state: .ending, removeCopy: true))
                == OpaqueMirrorCopy.endingNote(removing: true))
        #expect(OpaqueCopies.endNote(Self.row(state: .ending, removeCopy: false))?.contains("keeps its copy") == true)
        #expect(OpaqueCopies.endNote(Self.row(side: .host, state: .ended)) == OpaqueMirrorCopy.keptNote)
        #expect(OpaqueCopies.endNote(Self.row(state: .linked)) == nil)
    }

    /// Worth: a row decodes from the server's answer, its unknown side and state kept as themselves, and a newer
    /// daemon's row never fails the whole list.
    @Test func aRowDecodesFromTheWire() throws {
        let json = """
            {"links": [{"id": 4, "link_uid": "u", "side": "host", "peer_id": 2,
             "peer": {"id": 2, "node_id": "n", "name": "vps", "revoked": false}, "vault_uid": "AAAAAAAAAAAAAAAAAAAAAAAAAA",
             "vault_id": null, "display_name": "Finance", "size_bytes": 4096, "retention": 5, "retention_override": false,
             "retain": null,
             "owner_node_id": "n", "owner_key_fingerprint": "ab", "state": "parked", "told": false, "reason": null,
             "detail": null, "attempts": 0, "last_error": null, "created_at": 1, "updated_at": 1, "expires_at": 9,
             "linked_at": null, "finished_at": null, "remove_copy": null, "copy": null, "purge_copy": null,
             "boundary": {"version": "opaque.v1", "holds": ["ciphertext"], "never": ["keys"]}, "publish": null}]}
            """
        let list = try JSONDecoder().decode(Ws.Mirror.Opaque.List.Response.self, from: Data(json.utf8))
        let row = OpaqueCopy(try #require(list.links.first))
        #expect(row.side == .host && row.state == .other("parked") && row.peerName == "vps")
        #expect(row.vaultID == nil && row.expiresAt == 9 && !row.told && row.publish == nil)
        #expect(OpaqueCopies.action(for: row) == nil)
    }

    // MARK: Publishing

    /// Worth: publishing shows on the key owner's accepted copy only, with the reason in words (an unknown one as
    /// its code), so a host or an offer never shows a publish state it doesn't have.
    @Test func publishingShowsOnTheCoreOfAnAcceptedCopyOnly() {
        #expect(OpaqueCopies.publish(of: Self.row(state: .linked, publish: Self.publish()))?.state == .current)
        #expect(OpaqueCopies.publish(of: Self.row(state: .offered, publish: Self.publish())) == nil)
        #expect(OpaqueCopies.publish(of: Self.row(side: .host, state: .linked, publish: Self.publish())) == nil)
        #expect(OpaqueCopies.reason(Self.publish(.behind, reason: "host_busy")) == OpaqueMirrorCopy.reasonHostBusy)
        #expect(OpaqueCopies.reason(Self.publish(.failed, reason: "host_chain_diverged")) == OpaqueMirrorCopy.reasonDiverged)
        #expect(OpaqueCopies.reason(Self.publish(.failed, reason: "object_conflict")) == "object_conflict")
        #expect(OpaqueCopies.reason(Self.publish()) == nil)
        #expect(OpaqueCopies.publishLabel(Self.publish(.behind, reason: "peer_link_down"))
                == "Behind · the link to the server is down")
        #expect(OpaqueCopies.publishText(.other("draining")).label == "draining"
                && OpaqueCopies.publishText(.other("draining")).tone == .unknown)
        #expect(OpaqueMirrorCopy.generation(2, 5) == "generation 2 of 5")
        #expect(OpaqueMirrorCopy.generation(5, 5) == "generation 5")
        #expect(OpaqueMirrorCopy.generation(5, nil) == "generation 5")
    }

    /// Worth: what the copy can't restore in full is said, and from which generation on it can.
    @Test func anIncompleteCopySaysWhatIsRestorable() {
        #expect(OpaqueCopies.incompleteNote(Self.publish()) == nil)
        #expect(OpaqueCopies.incompleteNote(Self.publish(incompleteThrough: 2))?
            .contains("only generation 3 and later are restorable in full") == true)
        #expect(OpaqueCopies.incompleteNote(Self.publish(incompleteThrough: 3))?
            .contains("none it holds is restorable in full") == true)
    }

    /// Worth: a copy behind shows its next attempt and last error; a failed one says it waits on a person; a current
    /// one shows neither, so nobody waits on a retry that will never come.
    @Test func aCopyBehindShowsItsNextAttemptAndAFailedOneWaitsOnAPerson() {
        let behind = Self.publish(.behind, reason: "peer_link_down", detail: "the link to the server is down",
                                  nextAttemptAt: 1_800_000_200, attempts: 3)
        #expect(OpaqueCopies.nextAttempt(behind) == 1_800_000_200)
        #expect(OpaqueCopies.lastError(behind) == "Last error: the link to the server is down")
        #expect(!OpaqueCopies.waitsOnPerson(behind))
        #expect(OpaqueMirrorCopy.nextAttempt("in 2 minutes", 3) == "next attempt in 2 minutes (3 failed in a row)")
        #expect(OpaqueMirrorCopy.nextAttempt("in 2 minutes", 1) == "next attempt in 2 minutes")
        let failed = Self.publish(.failed, reason: "host_copy_missing", detail: "the server holds no copy")
        #expect(OpaqueCopies.nextAttempt(failed) == nil)
        #expect(OpaqueCopies.waitsOnPerson(failed))
        #expect(OpaqueCopies.nextAttempt(Self.publish(nextAttemptAt: 1_800_000_200)) == nil)
        #expect(OpaqueCopies.lastError(Self.publish(detail: "old")) == nil)
    }

    // MARK: Actions

    /// Worth: each row offers exactly the console's action: a host answers a pending offer, a core cancels one not
    /// accepted and syncs one accepted, a host removes a copy it holds or kept; nothing else acts.
    @Test func eachRowOffersTheConsolesAction() {
        #expect(OpaqueCopies.action(for: Self.row(side: .host, state: .pending)) == .answer)
        #expect(OpaqueCopies.action(for: Self.row(side: .core, state: .offered)) == .cancel)
        #expect(OpaqueCopies.action(for: Self.row(state: .linked)) == .sync)
        #expect(OpaqueCopies.action(for: Self.row(side: .host, state: .linked)) == .remove)
        #expect(OpaqueCopies.action(for: Self.row(side: .host, state: .ended)) == .remove)
        for state: OpaqueCopy.State in [.declined, .ending, .ended, .cancelled, .expired, .failed, .removed] {
            #expect(OpaqueCopies.action(for: Self.row(state: state)) == nil)
        }
        #expect(OpaqueCopies.action(for: Self.row(side: .host, state: .removed)) == nil)
        #expect(OpaqueCopies.action(for: Self.row(side: .other("relay"), state: .linked)) == nil)
    }

    /// Worth: only an accepted copy this server owns the keys of can be ended (with or without its vault), and Sync
    /// now isn't offered while a publish runs.
    @Test func onlyAnAcceptedCopyOfThisServerCanBeEnded() {
        #expect(OpaqueCopies.mayEnd(Self.row(state: .linked)))
        #expect(OpaqueCopies.mayEnd(Self.row(state: .linked, vaultID: nil)))
        #expect(!OpaqueCopies.mayEnd(Self.row(state: .offered)))
        #expect(!OpaqueCopies.mayEnd(Self.row(state: .ending)))
        #expect(!OpaqueCopies.mayEnd(Self.row(side: .host, state: .linked)))
        #expect(OpaqueCopies.maySyncNow(Self.row(state: .linked, publish: Self.publish(.behind))))
        #expect(!OpaqueCopies.maySyncNow(Self.row(state: .linked, publish: Self.publish(.publishing))))
        #expect(OpaqueCopies.anyPublishing([Self.row(state: .linked, publish: Self.publish(.publishing))]))
        #expect(!OpaqueCopies.anyPublishing([Self.row(side: .host, state: .linked, publish: Self.publish(.publishing))]))
    }

    /// Worth: every action names the row by its number, and ending carries the person's choice as `remove_copy`, both
    /// ways (a wrong flag deletes a copy the person meant to keep).
    @Test func actionsNameTheRowAndEndingCarriesTheChoice() throws {
        let r = Self.row()
        #expect(try Self.json(OpaqueCopies.acceptPayload(r)) == #"{"link":4}"#)
        #expect(try Self.json(OpaqueCopies.declinePayload(r)) == #"{"link":4}"#)
        #expect(try Self.json(OpaqueCopies.cancelPayload(r)) == #"{"link":4}"#)
        #expect(try Self.json(OpaqueCopies.syncPayload(r)) == #"{"link":4}"#)
        #expect(try Self.json(OpaqueCopies.removePayload(r)) == #"{"link":4}"#)
        #expect(try Self.json(OpaqueCopies.endPayload(r, .remove)) == #"{"link":4,"remove_copy":true}"#)
        #expect(try Self.json(OpaqueCopies.endPayload(r, .keep)) == #"{"link":4,"remove_copy":false}"#)
    }

    // MARK: Offering

    /// Worth: a server is offered a copy only while linked, connected and its hello names the feature, with the
    /// reason said otherwise.
    @Test func aServerIsOfferedACopyOnlyWhileConnectedWithTheFeature() {
        #expect(OpaqueCopies.whyUnavailable(Self.peer(), vaultID: 3, rows: [], mirrored: []) == nil)
        #expect(OpaqueCopies.whyUnavailable(Self.peer(revoked: true), vaultID: 3, rows: [], mirrored: []) == .revoked)
        #expect(OpaqueCopies.whyUnavailable(Self.peer(connected: false, features: nil), vaultID: 3, rows: [],
                                            mirrored: []) == .linkDown)
        #expect(OpaqueCopies.whyUnavailable(Self.peer(features: []), vaultID: 3, rows: [], mirrored: []) == .noFeature)
        #expect(OpaqueCopies.whyUnavailable(Self.peer(features: nil), vaultID: 3, rows: [], mirrored: []) == .noFeature)
        for why in OpaqueCopies.Unavailable.allCases { #expect(!why.sentence.isEmpty) }
    }

    /// Worth: a server that already holds the vault (an open copy until it is told it ended, a keyed mirror, a start)
    /// isn't offered it again, while another vault, another server or a copy held here doesn't block it.
    @Test func aServerThatHoldsTheVaultIsNotOfferedItAgain() {
        let open = Self.row(state: .linked)
        func why(_ peer: OpaqueCopies.OfferPeer = Self.peer(), _ vault: Int64? = 3, rows: [OpaqueCopy] = [],
                 mirrored: [MirroredVault] = []) -> OpaqueCopies.Unavailable? {
            OpaqueCopies.whyUnavailable(peer, vaultID: vault, rows: rows, mirrored: mirrored)
        }
        #expect(why(rows: [open]) == .holds)
        #expect(why(rows: [Self.row(state: .ending)]) == .holds)
        #expect(why(rows: [Self.row(state: .ended)]) == nil)
        #expect(why(Self.peer(), 9, rows: [open]) == nil)
        #expect(why(Self.peer(7), rows: [open]) == nil)
        #expect(why(rows: [Self.row(side: .host, state: .linked)]) == nil)
        #expect(why(mirrored: [Self.mirror()]) == .holds)
        #expect(why(mirrored: [Self.mirror(role: .starting, peerID: nil,
                                           start: .init(id: 1, side: "core", state: "offered", name: "V", peerID: 2))])
                == .holds)
        #expect(why(Self.peer(), nil, rows: [open], mirrored: [Self.mirror()]) == nil)
    }

    /// Worth: only this server's own vaults are offered, never a copy of another server's vault held here.
    @Test func onlyThisServersOwnVaultsAreOffered() {
        let mirrored = [
            Self.mirror(1, role: .core), Self.mirror(2, role: .mirror), Self.mirror(3, role: .orphaned),
            Self.mirror(4, role: .starting, start: .init(id: 1, side: "mirror", state: "offered", name: "V")),
            Self.mirror(5, role: .detached),
        ]
        #expect(OpaqueCopies.offerable([1, 2, 3, 4, 5, 6] as [Int64], id: { $0 }, mirrored: mirrored) == [1, 5, 6])
    }

    /// Worth: the retention is blank (the server's default, left unsent) or a whole number from 1 to 1000.
    @Test func theRetentionIsBlankOrAWholeNumberFrom1To1000() {
        #expect(OpaqueCopies.retention("") == .serverDefault)
        #expect(OpaqueCopies.retention("  ") == .serverDefault)
        #expect(OpaqueCopies.retention("5") == .value(5))
        #expect(OpaqueCopies.retention(" 1000 ") == .value(1000))
        for bad in ["0", "1001", "2.5", "-1", "five", "1e3", "00000", "٣"] {
            #expect(OpaqueCopies.retention(bad) == .invalid, "\(bad)")
        }
    }

    /// Worth: an offer is built only once a vault and an available server are chosen and the retention reads; the
    /// server's default is left unsent.
    @Test func anOfferIsBuiltOnlyWhenEverythingIsChosen() throws {
        func payload(_ vault: Int64?, _ peer: OpaqueCopies.OfferPeer?, _ retention: String = "",
                     rows: [OpaqueCopy] = []) -> Ws.Mirror.Opaque.Offer.Payload? {
            OpaqueCopies.offerPayload(vaultID: vault, peer: peer, retention: OpaqueCopies.retention(retention),
                                      rows: rows, mirrored: [])
        }
        #expect(payload(nil, Self.peer()) == nil)
        #expect(payload(3, nil) == nil)
        #expect(payload(3, Self.peer(), "0") == nil)
        #expect(payload(3, Self.peer(connected: false)) == nil)
        #expect(payload(3, Self.peer(), rows: [Self.row(state: .linked)]) == nil)
        #expect(try Self.json(try #require(payload(3, Self.peer()))) == #"{"peer":"2","vault_id":3}"#)
        #expect(try Self.json(try #require(payload(3, Self.peer(), "12"))) == #"{"peer":"2","retention":12,"vault_id":3}"#)
    }

    // MARK: Refusals

    /// Worth: typed refusals read as the console's sentences (an open offer is cancelled by its owner and declined
    /// here), every typed refusal the commands declare has words, and anything else keeps the server's own sentence.
    @Test func typedRefusalsReadAsTheConsolesSentences() {
        #expect(OpaqueCopies.refusalSentence("opaque_not_supported") == OpaqueMirrorCopy.refused["opaque_not_supported"])
        #expect(OpaqueCopies.refusalSentence("opaque_offer_open")?.contains("cancel it") == true)
        #expect(OpaqueCopies.refusalSentence("opaque_offer_open", side: .host)?.contains("decline it") == true)
        #expect(OpaqueCopies.refusalSentence("denied") == nil)
        #expect(OpaqueCopies.refusalSentence("something_new") == nil)
        #expect(OpaqueCopies.refusalSentence(nil as String?) == nil)
        for code in ["opaque_not_key_owner", "vault_pending_deletion", "vault_unavailable", "opaque_already_held",
                     "legacy_content", "opaque_bucket_only_files", "peer_not_linked", "peer_link_down",
                     "opaque_not_supported", "opaque_offer_not_pending", "opaque_fingerprint_mismatch",
                     "opaque_vault_exists", "opaque_no_space", "opaque_copy_held", "opaque_offer_finished",
                     "opaque_offer_open", "opaque_copy_ending", "opaque_copy_ended", "opaque_copy_not_held",
                     "opaque_vault_busy", "opaque_not_linked"] {
            #expect(OpaqueCopies.refusalSentence(code) != nil, "\(code)")
        }
        #expect(OpaqueCopies.refusalSentence(WsError.refused(code: "opaque_no_space", message: "no room"))
                == OpaqueMirrorCopy.refused["opaque_no_space"])
        let stepUp = WsError.stepUpRequired(.init(family: "data.destroy", target: "mirror.opaque.end:4",
                                                  methods: ["console_approval"]), message: "Approve it")
        #expect(OpaqueCopies.refusalSentence(stepUp) == nil)
        #expect(OpaqueCopies.refusalSentence(WsError.denied("no")) == nil)
    }

    /// Worth: the offer states the boundary in full before anything is sent (what the other server holds and never
    /// gets), and the end choices say what each does.
    @Test func theOfferStatesTheBoundaryAndTheEndChoicesTheirConsequences() {
        let holds = OpaqueMirrorCopy.offerHolds.joined(separator: " ")
        for fact in ["encrypted files", "encrypted manifest", "display name", "total size and object counts",
                     "each object’s size", "tell that a file changed", "key version numbers", "when changes happen",
                     "recovery envelopes", "useless without your recovery kit", "node id and key fingerprint"] {
            #expect(holds.contains(fact), "\(fact)")
        }
        let never = OpaqueMirrorCopy.offerNever.joined(separator: " ")
        #expect(never.contains("keys, in any form it can use") && never.contains("names, paths or contents"))
        #expect(OpaqueMirrorCopy.boundary.contains(
            "never gets the vault’s keys in any form it can use, its file names or paths"))
        #expect(OpaqueMirrorCopy.endRemoveHint("vps").contains("vps deletes the copy"))
        #expect(OpaqueMirrorCopy.endRemoveHint("vps").contains("can’t be undone"))
        #expect(OpaqueMirrorCopy.endKeepHint("vps").contains("vps keeps the ciphertext, closed"))
        #expect(OpaqueMirrorCopy.endBody("vps").contains("Ending until vps is told"))
    }

    /// Worth: no sentence a person reads carries a command name, a flag, a wire code or a config name (a raw
    /// `opaque_offer_open` or `mirror.opaque.end` in a callout is the defect), or a term retired by server #555
    /// ("sealed vault"; bare "no keys" for what the server that holds the copy has: it holds no usable keys).
    @Test func everySentenceIsPlain() throws {
        let C = OpaqueMirrorCopy.self
        let states: [OpaqueCopy.State] = [.offered, .pending, .linked, .ending, .ended, .removed, .declined, .cancelled,
                                          .expired, .failed]
        let publishes: [OpaqueCopy.Publish.State] = [.never, .publishing, .current, .behind, .failed]
        var texts: [String] = [
            C.title, C.description, C.pendingTitle, C.pendingDescription, C.boundary, C.noDataYet, C.acceptBody("vps"),
            C.declineBody("vps"), C.cancelBody("vps"), C.acceptedHint, C.keptNote, C.removeBody("vps"),
            C.endingNote(removing: true), C.endingNote(removing: false), C.needsPerson, C.history, C.offerDescription,
            C.offerVaultHint, C.offerServerHint, C.offerRetentionHint, C.offerRetentionInvalid, C.offerHistory,
            C.offeredHint, C.endBody("vps"), C.endLegend("vps"), C.endRemoveHint("vps"), C.endKeepHint("vps"),
            C.refusedOfferOpenHere, C.olderServer, C.incompleteFrom(2), C.incompleteAll(3),
        ]
        texts += C.offerHolds + C.offerNever + Array(C.refused.values)
        texts += states.map { OpaqueCopies.stateText($0).label } + publishes.map { OpaqueCopies.publishText($0).label }
        texts += OpaqueCopies.Unavailable.allCases.map(\.sentence) + Array(OpaqueCopies.reasonText.values)
        let command = try Regex(#"\b(mirror|peer|vault)\.[a-z_]+"#).ignoresCase()
        let code = try Regex(#"\b[a-z]+_[a-z_]+\b"#)
        for text in texts {
            #expect(text.firstMatch(of: command) == nil, "\(text)")
            #expect(text.firstMatch(of: code) == nil, "\(text)")
            #expect(!text.contains(" --") && !text.contains("vh ") && !text.contains("config.yaml"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("sealed vault"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("no keys"), "\(text)")
        }
    }
}
