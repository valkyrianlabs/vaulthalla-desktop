import Foundation
public import VHCore

/// One answered template field. The value is `SecretBytes`; the description never shows it.
public struct LockboxAnswer: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let field: LockboxTemplateField
    public let value: SecretBytes

    public var id: String { field.id }
    public var label: String { field.label }
    public var kind: LockboxFieldKind { field.kind }

    /// The value as text, for display or the pasteboard only. The returned `String` is not zeroed: don't keep it.
    public func revealValue() -> String { value.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } }

    public var description: String { "LockboxAnswer(\(field.id), \(field.kind.rawValue), redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["field": field]) }
}

/// A row the client added (`extra`). Its label is the client's own text, so it is kept out of descriptions too.
public struct LockboxExtra: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let label: String
    public let value: SecretBytes

    public func revealValue() -> String { value.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } }

    public var description: String { "LockboxExtra(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The decrypted payload (design/core/lockbox.md, "Envelope LBX1"), joined with the template:
/// `{"v":1,"fields":{"<id>":"<value>"},"extra":[{"label":"…","value":"…"}],"note":"…"}`.
public struct LockboxPayload: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let maxExtras = 16

    /// The answered fields in template order (a field left empty by the client is absent).
    public let answers: [LockboxAnswer]
    public let extras: [LockboxExtra]
    public let note: SecretBytes?
    /// Required fields with no answer (the page refuses to submit these; a hand-made envelope might not).
    public let missingRequired: [LockboxTemplateField]

    public enum Invalid: Error, Sendable, Equatable {
        /// Not one JSON object of valid UTF-8, a repeated key, or nested too deeply.
        case malformed
        case version
        case unknownKey(String)
        /// A field id the template does not have.
        case unknownField(String)
        /// A value that is not a string (field id, `note`).
        case notText(String)
        /// `extra` or `note` when the template does not allow it.
        case notAllowed(String)
        case tooManyExtras
        case extraMalformed(Int)
    }

    public func answer(for id: String) -> LockboxAnswer? { answers.first { $0.field.id == id } }

    /// Parses `plaintext` (what ``LBX1/open(envelope:key:recipientPublicKey:lockboxID:template:)`` returns) against
    /// the template the opener created. Values go from the plaintext straight into `SecretBytes`. Strict: unknown keys,
    /// unknown field ids, and `extra`/`note` the template does not allow are refused.
    public static func parse(_ plaintext: SecretBytes, template: LockboxTemplate) throws(Invalid) -> LockboxPayload {
        let doc: StrictJSON.Value
        do {
            doc = try StrictJSON.parse(plaintext, maxDepth: 3)
        } catch {
            throw .malformed
        }
        guard case .object(let members) = doc else { throw .malformed }
        var values: [String: SecretBytes] = [:]
        var extras: [LockboxExtra] = []
        var note: SecretBytes?
        var sawVersion = false
        for (key, value) in members {
            switch key {
            case "v":
                guard case .number("1") = value else { throw .version }
                sawVersion = true
            case "fields":
                guard case .object(let fields) = value else { throw .malformed }
                for (id, answer) in fields {
                    guard template.fields.contains(where: { $0.id == id }) else { throw .unknownField(id) }
                    guard case .string(let secret) = answer else { throw .notText(id) }
                    values[id] = secret
                }
            case "extra":
                guard template.allowExtra else { throw .notAllowed("extra") }
                guard case .array(let rows) = value else { throw .malformed }
                guard rows.count <= maxExtras else { throw .tooManyExtras }
                for (index, row) in rows.enumerated() {
                    guard case .object(let parts) = row, parts.count == 2 else { throw .extraMalformed(index) }
                    let p = Dictionary(parts, uniquingKeysWith: { a, _ in a })
                    guard let label = p["label"]?.text, case .string(let secret)? = p["value"]
                    else { throw .extraMalformed(index) }
                    extras.append(LockboxExtra(label: label, value: secret))
                }
            case "note":
                guard template.allowNote else { throw .notAllowed("note") }
                guard case .string(let secret) = value else { throw .notText("note") }
                note = secret
            default:
                throw .unknownKey(key)
            }
        }
        guard sawVersion else { throw .version }
        let answers = template.fields.compactMap { f in values[f.id].map { LockboxAnswer(field: f, value: $0) } }
        let missing = template.fields.filter { f in f.required && (values[f.id]?.count ?? 0) == 0 }
        return LockboxPayload(answers: answers, extras: extras, note: note, missingRequired: missing)
    }

    public var description: String {
        "LockboxPayload(\(answers.count) answers, \(extras.count) extras, note: \(note == nil ? "none" : "redacted"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["answers": answers, "extras": extras.count]) }
}
