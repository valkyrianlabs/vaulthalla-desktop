import SwiftUI
import VHCore
import VHNodes

/// One entry with everything the server recorded, in words, and the way to what it names.
struct AuditInspector: View {
    var entry: AuditEntry
    var node: Node
    var names: AuditNames

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 10) {
                        StatusBadge(label: entry.outcome.title, tone: entry.outcome.tone)
                        Text(entry.sentence)
                            .font(.groupTitle)
                            .foregroundStyle(.fg)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(AuditWords.moment(entry.at)).foregroundStyle(.fgMuted).monospacedDigit()
                    }
                    section("What was recorded", facts)
                    if !entry.details.isEmpty { section("Details", entry.details.map { ($0.label, $0.value) }) }
                    VStack(alignment: .leading, spacing: 9) {
                        SubHeading("In the server’s words")
                        Text(entry.recorded.isEmpty ? "Nothing beyond the action." : entry.recorded)
                            .font(.secondaryCode)
                            .foregroundStyle(.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    section("In the chain", [("Entry", String(entry.id)), ("Its hash", entry.hash), ("The one before", entry.previousHash)],
                            codes: ["Its hash", "The one before"])
                }
                .textSelection(.enabled)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
            footer
        }
        .font(.bodyText)
        .id(entry.id)
    }

    private var facts: [(String, String)] {
        [
            ("Who", entry.who ?? "Not named separately"),
            ("Kind", entry.kind.title),
            ("Action", entry.action),
            ("Vault", entry.vault ?? "None"),
            ("Item", entry.itemID.map { "\($0). The trail names files and folders by number, never by name." } ?? "None"),
            ("From", entry.origin ?? "Not recorded"),
            ("Importance", AuditWords.label(entry.level)),
        ]
    }

    private func section(_ title: String, _ items: [(String, String)], codes: Set<String> = []) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SubHeading(title)
            DefinitionList(items: items.map { (term: $0.0, value: $0.1) }, monospacedValues: codes, termWidth: 118)
        }
    }

    /// Only to what this viewer can open: the vaults and people the server lists for them.
    @ViewBuilder
    private var footer: some View {
        let people = [entry.personID, entry.subjectID].compactMap(\.self).compactMap { id in names.people[id].map { (id: id, name: $0) } }
        let vault = entry.vaultID.flatMap { id in names.vaults[id].map { (id: id, name: $0) } }
        if !people.isEmpty || vault != nil || entry.finding != nil {
            FlowLayout(spacing: 8) {
                if let finding = entry.finding {
                    Button("Open the Finding") { model.openFinding(finding, on: node.id) }
                }
                if let vault {
                    Button("Open \(vault.name)") { model.openVaultPage(vault.id, on: node.id) }
                }
                ForEach(people, id: \.id) { person in
                    Button("Open \(person.name)") { model.openPerson(person.id, on: node.id) }
                }
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 1) }
        }
    }
}
