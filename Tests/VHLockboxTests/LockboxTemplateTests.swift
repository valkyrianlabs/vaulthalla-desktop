import Foundation
import Testing
@testable import VHLockbox

struct LockboxTemplateTests {
    @Test func everyVectorTemplateParses() throws {
        for v in Vectors.positives {
            let t = try LockboxTemplate.parse(v["template"] as! String)
            #expect(t.v == 1)
            #expect(!t.fields.isEmpty)
        }
    }

    @Test func theBuilderReproducesTheVectorTemplatesByteForByte() throws {
        var a = LockboxTemplateBuilder(title: "Zugangsdaten für den Server ✓", from: "Valkyrian Labs (Cooper)",
                                       message: "Please send the admin login for the staging box.\nThanks!", allowNote: true)
        a.addField(label: "Username", kind: .username, required: true)
        a.addField(label: "Password", kind: .password, hint: "Case sensitive", required: true)

        let b = LockboxTemplateBuilder(title: "API key",
                                       fields: [LockboxTemplateField(id: "key", label: "API key", kind: .secret, required: true)])

        var c = LockboxTemplateBuilder(title: "Cloud account", from: "Ops", message: "Root account and recovery codes.",
                                       allowExtra: true)
        c.fields = [LockboxTemplateField(id: "url", label: "Console URL", kind: .url),
                    LockboxTemplateField(id: "email", label: "Account email", kind: .text, required: true),
                    LockboxTemplateField(id: "codes", label: "Recovery codes", kind: .note, hint: "One per line")]

        let vectors = Vectors.positives
        for (builder, v) in zip([a, b, c], vectors) {
            let built = try builder.build()
            #expect(built.text == v["template"] as? String, "\(v["name"]!)")
            #expect(hexText(built.sha256) == v["template_sha256_hex"] as? String)
            #expect(try LockboxTemplate.parse(built.text) == built.template)
        }
    }

    @Test func escapesLikeJSONStringify() throws {
        let t = LockboxTemplate(title: "a\"b\\c\u{1}\u{8}\u{c}\t\r\n/é😀",
                                fields: [LockboxTemplateField(id: "x", label: "X", kind: .text)])
        let text = try t.text()
        #expect(text.hasPrefix(#"{"v":1,"title":"a\"b\\c\u0001\b\f\t\r\n/é😀","#))
        #expect(try LockboxTemplate.parse(text).title == t.title)
    }

    @Test func codableRoundTrips() throws {
        let t = try LockboxTemplateBuilder(preset: .database).build().template
        let data = try JSONEncoder().encode(t)
        #expect(String(decoding: data, as: UTF8.self).contains("allow_extra"))
        #expect(try JSONDecoder().decode(LockboxTemplate.self, from: data) == t)
    }

    func field(_ id: String = "f", label: String = "L", kind: LockboxFieldKind = .text, hint: String = "") -> LockboxTemplateField {
        LockboxTemplateField(id: id, label: label, kind: kind, hint: hint)
    }

    @Test func modelLimits() throws {
        let ok = [field()]
        func check(_ t: LockboxTemplate, _ expected: LockboxTemplate.Invalid?) {
            do {
                let text = try t.text()
                #expect(expected == nil, "accepted \(t.title.prefix(10))")
                // Whatever the builder accepts, the node's rules (parse) accept.
                #expect(throws: Never.self) { try LockboxTemplate.parse(text) }
            } catch {
                #expect(error == expected)
            }
        }
        check(LockboxTemplate(title: "", fields: ok), .title)
        check(LockboxTemplate(title: "x", fields: ok), nil)
        check(LockboxTemplate(title: String(repeating: "ü", count: 120), fields: ok), nil)  // code points, not bytes
        check(LockboxTemplate(title: String(repeating: "x", count: 121), fields: ok), .title)
        check(LockboxTemplate(title: "t", from: String(repeating: "x", count: 120), fields: ok), nil)
        check(LockboxTemplate(title: "t", from: String(repeating: "x", count: 121), fields: ok), .from)
        check(LockboxTemplate(title: "t", message: String(repeating: "x", count: 2000), fields: ok), nil)
        check(LockboxTemplate(title: "t", message: String(repeating: "x", count: 2001), fields: ok), .message)
        check(LockboxTemplate(title: "t", fields: []), .fieldCount)
        check(LockboxTemplate(title: "t", fields: (0..<32).map { field("f\($0)") }), nil)
        check(LockboxTemplate(title: "t", fields: (0..<33).map { field("f\($0)") }), .fieldCount)
        for bad in ["", "A", "a-b", "é", String(repeating: "a", count: 33), "a b"] {
            check(LockboxTemplate(title: "t", fields: [field(bad)]), .fieldID(0))
        }
        check(LockboxTemplate(title: "t", fields: [field(String(repeating: "a", count: 32))]), nil)
        check(LockboxTemplate(title: "t", fields: [field("a"), field("a")]), .duplicateFieldID("a"))
        check(LockboxTemplate(title: "t", fields: [field(label: "")]), .label(0))
        check(LockboxTemplate(title: "t", fields: [field(label: String(repeating: "x", count: 80))]), nil)
        check(LockboxTemplate(title: "t", fields: [field(label: String(repeating: "x", count: 81))]), .label(0))
        check(LockboxTemplate(title: "t", fields: [field(hint: String(repeating: "x", count: 200))]), nil)
        check(LockboxTemplate(title: "t", fields: [field(hint: String(repeating: "x", count: 201))]), .hint(0))
        // 32 fields of long labels and hints in 4-byte characters: within every per-field limit, over 16 KiB.
        let big = (0..<32).map { field("f\($0)", label: String(repeating: "😀", count: 80), hint: String(repeating: "😀", count: 200)) }
        check(LockboxTemplate(title: "t", fields: big), .tooLarge)
    }

    @Test func theNodesRulesOnServedText() {
        let f = #"{"id":"a","label":"A","kind":"text"}"#
        func t(_ body: String) -> String { "{\"v\":1,\"title\":\"T\",\"fields\":[\(f)]\(body)}" }
        let cases: [(String, LockboxTemplate.Invalid?)] = [
            (t(""), nil),
            (t(#","from":"","message":"","allow_extra":true,"allow_note":false"#), nil),
            ("", .empty),
            ("[]", .malformed),
            ("{", .malformed),
            (#"{"v":1,"title":"T","fields":[{"id":"a","label":"A","kind":"text","hint":{"x":1}}]}"#, .malformed),  // too deep
            (t(#","x":1"#), .unknownKey("x")),
            (t(#","title":"U""#), .duplicateKey),
            (#"{"v":2,"title":"T","fields":[\#(f)]}"#, .version),
            (#"{"v":1.0,"title":"T","fields":[\#(f)]}"#, .version),
            (#"{"v":true,"title":"T","fields":[\#(f)]}"#, .version),
            (#"{"title":"T","fields":[\#(f)]}"#, .version),
            (#"{"v":1,"fields":[\#(f)]}"#, .title),
            (#"{"v":1,"title":5,"fields":[\#(f)]}"#, .title),
            (#"{"v":1,"title":"T","from":null,"fields":[\#(f)]}"#, .from),
            (#"{"v":1,"title":"T"}"#, .fieldCount),
            (#"{"v":1,"title":"T","fields":[]}"#, .fieldCount),
            (#"{"v":1,"title":"T","fields":[1]}"#, .fieldMalformed(0)),
            (#"{"v":1,"title":"T","fields":[{"id":"a","label":"A"}]}"#, .fieldMalformed(0)),
            (#"{"v":1,"title":"T","fields":[{"id":"a","label":"A","kind":"pin"}]}"#, .kind(0)),
            (#"{"v":1,"title":"T","fields":[{"id":"a","label":"A","kind":"text","x":1}]}"#, .unknownKey("fields[0].x")),
            (#"{"v":1,"title":"T","fields":[{"id":"a","label":"A","kind":"text","required":"yes"}]}"#,
             .flag("fields[0].required")),
            (t(#","allow_note":1"#), .flag("allow_note")),
            (#"{"v":1,"title":"T","fields":[{"id":"a","label":"A","kind":"text","hint":5}]}"#, .hint(0)),
            (#"{"v":1,"title":"\ud800","fields":[\#(f)]}"#, .malformed),  // lone surrogate
            (#"{"v":1,"title":"T","fields":[\#(f)]} x"#, .malformed),
        ]
        for (text, expected) in cases {
            do {
                _ = try LockboxTemplate.parse(text)
                #expect(expected == nil, "accepted \(text)")
            } catch {
                #expect(error == expected, "\(text)")
            }
        }
        let padded = t("") + String(repeating: " ", count: LockboxTemplate.maxBytes - t("").utf8.count)
        #expect(throws: Never.self) { try LockboxTemplate.parse(padded) }
        #expect(throws: LockboxTemplate.Invalid.tooLarge) { try LockboxTemplate.parse(padded + " ") }
    }

    @Test func presetsBuildValidTemplates() throws {
        for preset in LockboxPreset.allCases {
            let built = try LockboxTemplateBuilder(preset: preset).build()
            #expect(built.template.title == preset.title)
            #expect(built.template.fields == preset.fields)
            #expect(Set(preset.fields.map(\.id)).count == preset.fields.count)
            #expect(preset.fields.contains { $0.required })
            #expect(try LockboxTemplate.parse(built.text) == built.template)
        }
    }

    @Test func builderMakesUniqueIDs() throws {
        var b = LockboxTemplateBuilder(title: "Two logins", preset: nil)
        b.add(.websiteLogin)
        b.add(.websiteLogin)
        #expect(b.fields.map(\.id) == ["url", "username", "password", "url_2", "username_2", "password_2"])
        #expect(b.addField(label: "Recovery codes (backup)", kind: .note) == "recovery_codes_backup")
        #expect(b.addField(label: "Recovery codes / backup", kind: .note) == "recovery_codes_backup_2")
        #expect(b.addField(label: "✓✓✓", kind: .text) == "field")
        #expect(b.addField(label: String(repeating: "abc ", count: 20), kind: .text).count == 32)
        _ = try b.build()
    }
}

extension LockboxTemplateBuilder {
    init(title: String, preset: LockboxPreset?) {
        self.init(title: title)
        if let preset { add(preset) }
    }
}
