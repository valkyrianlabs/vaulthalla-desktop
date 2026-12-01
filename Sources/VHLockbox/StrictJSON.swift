import Foundation
import VHCore

/// A small, strict JSON reader for the two documents Lockbox reads: the template (the node's rules: one object,
/// no repeated keys, no nesting deeper than a template has, valid UTF-8) and the decrypted payload, whose string
/// values are credentials. Every string value is unescaped into a zeroed scratch buffer and handed over as
/// `SecretBytes`, so a payload value never becomes a Swift `String` here. Member names are plain strings.
enum StrictJSON {
    enum Failure: Error, Equatable, Sendable {
        case malformed
        case duplicateKey
        case tooDeep
        case invalidUTF8
    }

    indirect enum Value {
        case object([(key: String, value: Value)])
        case array([Value])
        case string(SecretBytes)
        /// The number's literal text, as written.
        case number(String)
        case bool(Bool)
        case null

        var text: String? {
            guard case .string(let s) = self else { return nil }
            return s.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        }
    }

    /// Parses one document. `maxDepth` counts containers: the root object is depth 1.
    static func parse(_ bytes: UnsafeRawBufferPointer, maxDepth: Int) throws(Failure) -> Value {
        var parser = Parser(b: bytes, maxDepth: maxDepth)
        parser.skipSpace()
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.i == bytes.count else { throw .malformed }
        return value
    }

    /// The same document from `SecretBytes`, without copying it out.
    static func parse(_ secret: SecretBytes, maxDepth: Int) throws(Failure) -> Value {
        let result: Result<Value, Failure> = secret.withUnsafeBytes { raw in
            Result { () throws(Failure) -> Value in try parse(raw, maxDepth: maxDepth) }
        }
        return try result.get()
    }

    static func parse(_ bytes: [UInt8], maxDepth: Int) throws(Failure) -> Value {
        let result: Result<Value, Failure> = bytes.withUnsafeBytes { raw in
            Result { () throws(Failure) -> Value in try parse(raw, maxDepth: maxDepth) }
        }
        return try result.get()
    }

    private struct Parser {
        let b: UnsafeRawBufferPointer
        let maxDepth: Int
        var i = 0

        mutating func skipSpace() {
            while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0A || b[i] == 0x0D { i += 1 }
        }

        mutating func value(depth: Int) throws(Failure) -> Value {
            guard i < b.count else { throw .malformed }
            switch b[i] {
            case UInt8(ascii: "{"): return try object(depth: depth + 1)
            case UInt8(ascii: "["): return try array(depth: depth + 1)
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try literal("true"); return .bool(true)
            case UInt8(ascii: "f"): try literal("false"); return .bool(false)
            case UInt8(ascii: "n"): try literal("null"); return .null
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return .number(try number())
            default: throw .malformed
            }
        }

        mutating func literal(_ word: String) throws(Failure) {
            let bytes = Array(word.utf8)
            guard i + bytes.count <= b.count else { throw .malformed }
            for k in 0..<bytes.count where b[i + k] != bytes[k] { throw .malformed }
            i += bytes.count
        }

        mutating func object(depth: Int) throws(Failure) -> Value {
            guard depth <= maxDepth else { throw .tooDeep }
            i += 1
            var members: [(key: String, value: Value)] = []
            var seen = Set<String>()
            skipSpace()
            if i < b.count, b[i] == UInt8(ascii: "}") {
                i += 1
                return .object([])
            }
            while true {
                skipSpace()
                guard i < b.count, b[i] == UInt8(ascii: "\"") else { throw .malformed }
                let key = try string().withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                guard seen.insert(key).inserted else { throw .duplicateKey }
                skipSpace()
                guard i < b.count, b[i] == UInt8(ascii: ":") else { throw .malformed }
                i += 1
                skipSpace()
                members.append((key, try value(depth: depth)))
                skipSpace()
                guard i < b.count else { throw .malformed }
                if b[i] == UInt8(ascii: ",") {
                    i += 1
                    continue
                }
                guard b[i] == UInt8(ascii: "}") else { throw .malformed }
                i += 1
                return .object(members)
            }
        }

        mutating func array(depth: Int) throws(Failure) -> Value {
            guard depth <= maxDepth else { throw .tooDeep }
            i += 1
            var items: [Value] = []
            skipSpace()
            if i < b.count, b[i] == UInt8(ascii: "]") {
                i += 1
                return .array([])
            }
            while true {
                skipSpace()
                items.append(try value(depth: depth))
                skipSpace()
                guard i < b.count else { throw .malformed }
                if b[i] == UInt8(ascii: ",") {
                    i += 1
                    continue
                }
                guard b[i] == UInt8(ascii: "]") else { throw .malformed }
                i += 1
                return .array(items)
            }
        }

        mutating func number() throws(Failure) -> String {
            let start = i
            func digits(_ j: inout Int) -> Int {
                let from = j
                while j < b.count, b[j] >= UInt8(ascii: "0"), b[j] <= UInt8(ascii: "9") { j += 1 }
                return j - from
            }
            var j = i
            if b[j] == UInt8(ascii: "-") { j += 1 }
            guard j < b.count else { throw .malformed }
            if b[j] == UInt8(ascii: "0") {
                j += 1
            } else {
                guard digits(&j) > 0 else { throw .malformed }
            }
            if j < b.count, b[j] == UInt8(ascii: ".") {
                j += 1
                guard digits(&j) > 0 else { throw .malformed }
            }
            if j < b.count, b[j] == UInt8(ascii: "e") || b[j] == UInt8(ascii: "E") {
                j += 1
                if j < b.count, b[j] == UInt8(ascii: "+") || b[j] == UInt8(ascii: "-") { j += 1 }
                guard digits(&j) > 0 else { throw .malformed }
            }
            i = j
            return String(decoding: UnsafeRawBufferPointer(rebasing: b[start..<j]), as: UTF8.self)
        }

        /// A string value; `i` is on its opening quote. Unescaped into zeroed scratch sized up front (no regrowth).
        mutating func string() throws(Failure) -> SecretBytes {
            var end = i + 1
            while end < b.count, b[end] != UInt8(ascii: "\"") {
                end += b[end] == UInt8(ascii: "\\") ? 2 : 1
            }
            guard end < b.count else { throw .malformed }
            var out = [UInt8]()
            out.reserveCapacity(end - i)
            defer { out.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
            i += 1
            while i < end {
                let c = b[i]
                if c < 0x20 { throw .malformed }
                guard c == UInt8(ascii: "\\") else {
                    out.append(c)
                    i += 1
                    continue
                }
                guard i + 1 < end else { throw .malformed }
                let e = b[i + 1]
                i += 2
                switch e {
                case UInt8(ascii: "\""): out.append(0x22)
                case UInt8(ascii: "\\"): out.append(0x5C)
                case UInt8(ascii: "/"): out.append(0x2F)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var scalar = try hex4(end: end)
                    if (0xD800...0xDBFF).contains(scalar) {
                        guard i + 1 < end, b[i] == UInt8(ascii: "\\"), b[i + 1] == UInt8(ascii: "u") else { throw .malformed }
                        i += 2
                        let low = try hex4(end: end)
                        guard (0xDC00...0xDFFF).contains(low) else { throw .malformed }
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(scalar) {
                        throw .malformed
                    }
                    appendUTF8(scalar, to: &out)
                default: throw .malformed
                }
            }
            i = end + 1
            guard out.withUnsafeBufferPointer({ isValidUTF8($0) }) else { throw .invalidUTF8 }
            return SecretBytes(out)
        }

        mutating func hex4(end: Int) throws(Failure) -> UInt32 {
            guard i + 4 <= end else { throw .malformed }
            var v: UInt32 = 0
            for _ in 0..<4 {
                let c = b[i]
                let d: UInt32
                switch c {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): d = UInt32(c - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): d = UInt32(c - UInt8(ascii: "a") + 10)
                case UInt8(ascii: "A")...UInt8(ascii: "F"): d = UInt32(c - UInt8(ascii: "A") + 10)
                default: throw .malformed
                }
                v = v << 4 | d
                i += 1
            }
            return v
        }
    }

    private static func appendUTF8(_ scalar: UInt32, to out: inout [UInt8]) {
        switch scalar {
        case 0..<0x80:
            out.append(UInt8(scalar))
        case 0x80..<0x800:
            out.append(UInt8(0xC0 | scalar >> 6))
            out.append(UInt8(0x80 | scalar & 0x3F))
        case 0x800..<0x10000:
            out.append(UInt8(0xE0 | scalar >> 12))
            out.append(UInt8(0x80 | scalar >> 6 & 0x3F))
            out.append(UInt8(0x80 | scalar & 0x3F))
        default:
            out.append(UInt8(0xF0 | scalar >> 18))
            out.append(UInt8(0x80 | scalar >> 12 & 0x3F))
            out.append(UInt8(0x80 | scalar >> 6 & 0x3F))
            out.append(UInt8(0x80 | scalar & 0x3F))
        }
    }

    /// Well-formed UTF-8 (no overlongs, surrogates or code points past U+10FFFF).
    static func isValidUTF8(_ s: UnsafeBufferPointer<UInt8>) -> Bool {
        var i = 0
        while i < s.count {
            let c = s[i]
            let need: Int
            var lo: UInt8 = 0x80, hi: UInt8 = 0xBF
            switch c {
            case 0x00...0x7F: i += 1; continue
            case 0xC2...0xDF: need = 1
            case 0xE0: need = 2; lo = 0xA0
            case 0xE1...0xEC, 0xEE...0xEF: need = 2
            case 0xED: need = 2; hi = 0x9F
            case 0xF0: need = 3; lo = 0x90
            case 0xF1...0xF3: need = 3
            case 0xF4: need = 3; hi = 0x8F
            default: return false
            }
            guard i + need < s.count else { return false }
            guard s[i + 1] >= lo, s[i + 1] <= hi else { return false }
            var k = 2
            while k <= need {
                guard s[i + k] >= 0x80, s[i + k] <= 0xBF else { return false }
                k += 1
            }
            i += need + 1
        }
        return true
    }

    /// A JSON string literal for `value`, escaped exactly as JavaScript's `JSON.stringify` escapes it (the web page
    /// and the console build templates with it): `\"`, `\\`, `\b \f \n \r \t`, other controls as `\u00xx`, the rest
    /// as raw UTF-8.
    static func quote(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{00}"..."\u{1F}": out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
