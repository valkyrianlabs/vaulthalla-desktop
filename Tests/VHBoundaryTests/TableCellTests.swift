import Foundation
import Testing

/// When a row leaves a SwiftUI `Table` (a filter, a deletion, a switch that hides it), its cells are built once more without the
/// window's environment. A cell that requires an object from it (`@Environment(AppModel.self) private var model`) ends the app
/// there, so a cell is handed what it reads. `tools/ui/typing.sh` proves it in the running app; this names the cell in CI.
@Suite struct TableCellTests {
    /// The views that can't do without an object from the environment, by name, and what each view's code builds.
    static func views(_ files: [String]) throws -> (requiring: Set<String>, building: [String: Set<String>]) {
        let declaration = try Regex(#"(?m)^(?:private |fileprivate |nonisolated )*(?:struct|class|final class|enum|extension|actor|protocol) (\w+)"#)
        let required = try Regex(#"@Environment\(\w+\.self\)[^\n]*var \w+(?!\s*:[^\n]*\?)[ \t]*(?::[^\n?]*)?\n"#)
        var requiring: Set<String> = [], building: [String: Set<String>] = [:]
        for code in files {
            for match in code.matches(of: declaration) {
                // A type at the file's own level ends at the first brace that stands alone at the margin.
                let rest = code[match.range.lowerBound...]
                let body = rest[..<(rest.range(of: "\n}")?.upperBound ?? rest.endIndex)]
                let name = String(match.output[1].substring!)
                guard body.contains("var body: some View") || body.contains("func body(content: Content)") else { continue }
                if body.contains(required) { requiring.insert(name) }
                building[name, default: []].formUnion(try built(String(body)))
            }
        }
        return (requiring, building)
    }

    /// What is built by name in this code: `Name(`.
    static func built(_ code: String) throws -> Set<String> {
        Set(code.matches(of: try Regex(#"\b([A-Z]\w+)\("#)).map { String($0.output[1].substring!) })
    }

    /// The code of each `TableColumn`'s cells.
    static func cells(_ code: String) -> [String] {
        code.ranges(of: "TableColumn(").compactMap { column in
            guard let open = code[column.upperBound...].firstIndex(of: "{") else { return nil }
            var depth = 0
            for index in code[open...].indices {
                if code[index] == "{" { depth += 1 } else if code[index] == "}" { depth -= 1 }
                if depth == 0 { return String(code[open...index]) }
            }
            return nil
        }
    }

    /// The views among a table's cells, and inside those, that require an object from the environment.
    static func offenders(_ files: [String]) throws -> Set<String> {
        let (requiring, building) = try views(files)
        var seen: Set<String> = []
        var next = try files.flatMap(cells).reduce(into: Set<String>()) { $0.formUnion(try built($1)) }
        while !next.isEmpty {
            seen.formUnion(next)
            next = next.reduce(into: Set<String>()) { $0.formUnion(building[$1] ?? []) }.subtracting(seen)
        }
        return seen.intersection(requiring)
    }

    @Test func noTableCellRequiresAnObjectFromTheEnvironment() throws {
        let files = try SpaceBoundaryTests.sources("App/Vaulthalla").map(\.code)
        #expect(files.contains { $0.contains("TableColumn(") })
        let offenders = try Self.offenders(files)
        #expect(offenders == [], "Hand these views what they read: \(offenders.sorted().joined(separator: ", "))")
    }

    @Test func theCheckSeesSuchACell() throws {
        let table = "struct Page: View {\n    var body: some View { Table(rows) { TableColumn(\"Name\") { row in HStack { Outer(row) } } } }\n}\n"
        let outer = "struct Outer: View {\n    var body: some View { Mark() }\n}\n"
        func mark(_ line: String) -> String { "struct Mark: View {\n    \(line)\n    var body: some View { Text(\"\") }\n}\n" }
        #expect(try Self.offenders([table, outer, mark("@Environment(AppModel.self) private var model")]) == ["Mark"])
        #expect(try Self.offenders([table, outer, mark("@Environment(AppModel.self) private var model: AppModel?")]) == [])
        #expect(try Self.offenders([table, outer, mark("var model: AppModel")]) == [])
    }
}
