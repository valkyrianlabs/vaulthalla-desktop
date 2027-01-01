import SwiftUI
import VHContract
import VHNodes

/// The filters the server applies: who, what kind of action, which vault, when and how it ended.
struct AuditFilterBar: View {
    @Binding var filter: AuditFilter
    @Binding var search: String
    var names: AuditNames
    var people: [WsModel.UserSummary]

    @State private var choosesDays = false
    @State private var from = Date.now
    @State private var to = Date.now

    private enum Period: Hashable { case any, day, week, month, days }

    var body: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            picker("Person", $filter.person, says: filter.person.map { names.people[$0] ?? "User \($0)" } ?? "Anyone", help: "Only what one person did") {
                Text("Anyone").tag(Int64?.none)
                Divider()
                ForEach(known(people.filter { !$0.systemOnly || $0.id == filter.person }.map(\.id), filter.person, names.people), id: \.self) {
                    Text(names.people[$0] ?? "User \($0)").tag(Int64?.some($0))
                }
            }
            picker("Kind", $filter.kind, says: filter.kind?.title ?? "Any Action", help: "Only one kind of action") {
                Text("Any Action").tag(AuditKind?.none)
                Divider()
                ForEach(AuditKind.all) { Text($0.title).tag(AuditKind?.some($0)) }
            }
            picker("Vault", $filter.vault, says: filter.vault.map { names.vaults[$0] ?? "Vault \($0)" } ?? "Any Vault", help: "Only what happened in one vault") {
                Text("Any Vault").tag(Int64?.none)
                Divider()
                ForEach(known(Array(names.vaults.keys), filter.vault, names.vaults), id: \.self) {
                    Text(names.vaults[$0] ?? "Vault \($0)").tag(Int64?.some($0))
                }
            }
            picker("When", period, says: periodTitle, help: "Only what happened in this time") {
                Text("Any Time").tag(Period.any)
                Divider()
                Text("Last 24 Hours").tag(Period.day)
                Text("Last 7 Days").tag(Period.week)
                Text("Last 30 Days").tag(Period.month)
                Divider()
                Text(chosenDays ?? "Choose Days…").tag(Period.days)
            }
            .popover(isPresented: $choosesDays, arrowEdge: .bottom) { days }
            picker("Outcome", $filter.outcome, says: filter.outcome.map { AuditOutcome($0.rawValue).title } ?? "Any Outcome", help: "Only what ended this way") {
                Text("Any Outcome").tag(AuditOutcomeFilter?.none)
                Divider()
                ForEach(AuditOutcomeFilter.allCases, id: \.self) { Text(AuditOutcome($0.rawValue).title).tag(AuditOutcomeFilter?.some($0)) }
            }
            if filter.isNarrowed {
                if case .days = filter.period { Button("Change Days…") { openDays() } }
                Button("Clear") {
                    search = ""
                    filter.clear()
                }
                .help("Show everything again")
            }
        }
    }

    /// As wide as what is chosen, not as the longest it could be: all five fit beside a sidebar.
    private func picker<Value: Hashable>(_ title: String, _ value: Binding<Value>, says chosen: String, help: String,
                                         @ViewBuilder _ options: () -> some View) -> some View {
        Menu {
            Picker(title, selection: value) { options() }
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            Text(chosen.count > 26 ? chosen.prefix(25) + "…" : chosen)
        }
        .fixedSize()
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(chosen)
    }

    /// By name. The chosen one is always among them, also where this role can't list them.
    private func known(_ ids: [Int64], _ chosen: Int64?, _ names: [Int64: String]) -> [Int64] {
        Set(ids + [chosen].compactMap(\.self)).sorted {
            (names[$0] ?? "User \($0)").localizedStandardCompare(names[$1] ?? "User \($1)") == .orderedAscending
        }
    }

    // MARK: Days

    private var period: Binding<Period> {
        Binding {
            switch filter.period {
            case .any: .any
            case .day: .day
            case .week: .week
            case .month: .month
            case .days: .days
            }
        } set: { period in
            switch period {
            case .any: filter.setPeriod(.any)
            case .day: filter.setPeriod(.day)
            case .week: filter.setPeriod(.week)
            case .month: filter.setPeriod(.month)
            case .days: openDays()
            }
        }
    }

    private var periodTitle: String {
        switch filter.period {
        case .any: "Any Time"
        case .day: "Last 24 Hours"
        case .week: "Last 7 Days"
        case .month: "Last 30 Days"
        case .days: chosenDays ?? "Any Time"
        }
    }

    private var chosenDays: String? {
        guard case .days(let one, let other) = filter.period else { return nil }
        let days = [min(one, other), max(one, other)].map { $0.formatted(.dateTime.month(.abbreviated).day()) }
        return days[0] == days[1] ? days[0] : "\(days[0]) – \(days[1])"
    }

    private func openDays() {
        if case .days(let one, let other) = filter.period { (from, to) = (one, other) } else { (from, to) = (.now.addingTimeInterval(-7 * 86_400), .now) }
        choosesDays = true
    }

    private var days: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                DatePicker("From", selection: $from, in: ...Date.now, displayedComponents: .date)
                DatePicker("To", selection: $to, in: ...Date.now, displayedComponents: .date)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { choosesDays = false }
                    .keyboardShortcut(.cancelAction)
                Button("Show") {
                    filter.setPeriod(.days(from, to))
                    choosesDays = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 260)
    }
}
