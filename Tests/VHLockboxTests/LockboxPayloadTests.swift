import Foundation
import Testing
import VHCore
@testable import VHLockbox

struct LockboxPayloadTests {
    func secret(_ s: String) -> SecretBytes { SecretBytes(Array(s.utf8)) }

    @Test func parsesEveryVectorPayloadInTemplateOrder() throws {
        for v in Vectors.positives {
            let template = try LockboxTemplate.parse(v["template"] as! String)
            let opened = try LBX1.open(envelope: hex(v["envelope_hex"]), key: Vectors.recipientKey,
                                       recipientPublicKey: Vectors.recipientPublic,
                                       lockboxID: UUID(uuidString: v["lockbox_id"] as! String)!, template: v["template"] as! String)
            let payload = try LockboxPayload.parse(opened, template: template)
            let json = try JSONSerialization.jsonObject(with: Data((v["payload_json"] as! String).utf8)) as! [String: Any]
            let fields = json["fields"] as! [String: String]
            #expect(payload.answers.map(\.id) == template.fields.map(\.id).filter { fields[$0] != nil })
            for answer in payload.answers {
                #expect(answer.revealValue() == fields[answer.id])
                #expect(answer.label == template.fields.first { $0.id == answer.id }!.label)
            }
            #expect(payload.extras.count == (json["extra"] as? [Any])?.count ?? 0)
            #expect(payload.note.map(text) == json["note"] as? String)
        }
    }

    @Test func joinsSmallVector() throws {
        let v = Vectors.positives[0]
        let template = try LockboxTemplate.parse(v["template"] as! String)
        let payload = try LockboxPayload.parse(secret(v["payload_json"] as! String), template: template)
        #expect(payload.answers.map(\.kind) == [.username, .password])
        #expect(payload.answer(for: "password")?.revealValue() == "correct horse battery staple ✓")
        #expect(payload.note.map(text) == "Läuft bis Freitag.")
        #expect(payload.missingRequired.isEmpty)
    }

    let template = LockboxTemplate(
        title: "T",
        fields: [LockboxTemplateField(id: "user", label: "User", kind: .username, required: true),
                 LockboxTemplateField(id: "pw", label: "Password", kind: .password, required: true),
                 LockboxTemplateField(id: "url", label: "URL", kind: .url)],
        allowExtra: true, allowNote: true)

    @Test func extrasNoteAndMissingRequired() throws {
        let p = try LockboxPayload.parse(secret(
            #"{"v":1,"fields":{"url":"https://x","pw":"päss\n\"q\""},"extra":[{"label":"PIN","value":"1234"}],"note":"n"}"#),
            template: template)
        #expect(p.answers.map(\.id) == ["pw", "url"])
        #expect(p.answer(for: "pw")?.revealValue() == "päss\n\"q\"")
        #expect(p.extras.map(\.label) == ["PIN"])
        #expect(p.extras.first?.revealValue() == "1234")
        #expect(p.missingRequired.map(\.id) == ["user"])
    }

    @Test func refusals() {
        let strict = LockboxTemplate(title: "T", fields: template.fields)  // no extra, no note
        let extras = (0..<17).map { _ in #"{"label":"a","value":"b"}"# }.joined(separator: ",")
        let cases: [(String, LockboxTemplate, LockboxPayload.Invalid)] = [
            ("", template, .malformed),
            ("[]", template, .malformed),
            (#"{"v":1,"fields":{"pw":"a","pw":"b"}}"#, template, .malformed),
            (#"{"v":2,"fields":{}}"#, template, .version),
            (#"{"fields":{}}"#, template, .version),
            (#"{"v":1,"fields":{},"x":1}"#, template, .unknownKey("x")),
            (#"{"v":1,"fields":{"nope":"a"}}"#, template, .unknownField("nope")),
            (#"{"v":1,"fields":{"pw":1}}"#, template, .notText("pw")),
            (#"{"v":1,"fields":{},"extra":[{"label":"a","value":"b"}]}"#, strict, .notAllowed("extra")),
            (#"{"v":1,"fields":{},"note":"n"}"#, strict, .notAllowed("note")),
            (#"{"v":1,"fields":{},"note":5}"#, template, .notText("note")),
            ("{\"v\":1,\"fields\":{},\"extra\":[\(extras)]}", template, .tooManyExtras),
            (#"{"v":1,"fields":{},"extra":[{"label":"a"}]}"#, template, .extraMalformed(0)),
            (#"{"v":1,"fields":{},"extra":[{"label":"a","value":"b","x":"c"}]}"#, template, .extraMalformed(0)),
            (#"{"v":1,"fields":{"pw":"\udc00"}}"#, template, .malformed),
        ]
        for (json, t, expected) in cases {
            #expect(throws: expected, "\(json)") { try LockboxPayload.parse(secret(json), template: t) }
        }
        // Invalid UTF-8 bytes in a value.
        var bytes = Array(#"{"v":1,"fields":{"pw":"xx"}}"#.utf8)
        bytes[bytes.count - 4] = 0xFF
        #expect(throws: LockboxPayload.Invalid.malformed) { try LockboxPayload.parse(SecretBytes(bytes), template: template) }
    }

    @Test func descriptionsNeverShowValues() throws {
        let value = "hunter2-SECRET"
        let p = try LockboxPayload.parse(secret(
            "{\"v\":1,\"fields\":{\"pw\":\"\(value)\"},\"extra\":[{\"label\":\"label-\(value)\",\"value\":\"\(value)\"}],\"note\":\"\(value)\"}"),
            template: template)
        var dumped = ""
        dump(p, to: &dumped)
        var dumpedExtra = ""
        dump(p.extras[0], to: &dumpedExtra)
        let texts = [p.description, p.debugDescription, "\(p)", String(reflecting: p), dumped, dumpedExtra,
                     "\(p.answers)", "\(p.answers[0])", String(reflecting: p.answers[0]), "\(p.extras)", "\(p.extras[0])",
                     "\(p.note!)"]
        for t in texts { #expect(!t.contains(value), "\(t)") }
        #expect(p.answers[0].description.contains("pw"))

        let key = try LockboxKeys(preferEnclave: false).create()
        let scalarHex = hexText(key.storedRepresentation)
        var dumpedKey = ""
        dump(key, to: &dumpedKey)
        var dumpedSoftware = ""
        dump(key.opener, to: &dumpedSoftware)
        for t in ["\(key)", String(reflecting: key), dumpedKey, dumpedSoftware, "\(key.opener)"] {
            #expect(!t.contains(scalarHex), "\(t)")
            #expect(!t.contains(key.storedRepresentation.base64EncodedString()), "\(t)")
        }
    }
}
