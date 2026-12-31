import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The Sync page's "Changed outside Vaulthalla": what somebody changed in a bucket itself, with the versions the server
/// kept, until a person decides (`sync.outside.*`). Nothing is shown while there is nothing, or on an older server.
struct OutsideChangesPanel: View {
    var node: Node
    var now: Date

    @Environment(NodeQueries.self) private var queries

    /// The node's list, or nil where the server doesn't have it.
    static func query(_ queries: NodeQueries) -> NodeQuery<Ws.Sync.Outside.List>? {
        queries.supports(command: .syncOutsideList) == .no ? nil : queries.query(Ws.Sync.Outside.List.self, .init())
    }

    var body: some View {
        if let list = Self.query(queries) {
            OutsideEvents(node: node, list: list, queries: queries, now: now)
                .task(id: ObjectIdentifier(list)) { await list.observe(polling: .seconds(60)) }
        }
    }
}

private struct OutsideEvents: View {
    var node: Node
    var list: NodeQuery<Ws.Sync.Outside.List>
    var now: Date

    @State private var decider: OutsideDecider
    /// Vaults whose advice was waved off, "node/vault": said once.
    @AppStorage("VHOutsideAdviceDismissed") private var dismissed = ""

    init(node: Node, list: NodeQuery<Ws.Sync.Outside.List>, queries: NodeQueries, now: Date) {
        self.node = node
        self.list = list
        self.now = now
        _decider = State(initialValue: OutsideDecider(queries: queries))
    }

    var body: some View {
        let events = list.value?.events ?? []
        let clock = list.value.map { ServerClock(serverNow: $0.now, received: list.updatedAt ?? now) } ?? ServerClock()
        VStack(alignment: .leading, spacing: 12) {
            if !events.isEmpty || !decider.outcome.isEmpty || decider.error != nil {
                Panel(title: "Changed outside Vaulthalla",
                      subtitle: "Somebody changed these files in the bucket itself. The vault followed. Which version should stay?") {
                    VStack(alignment: .leading, spacing: 16) {
                        if !decider.outcome.isEmpty {
                            Callout(tone: .info, systemImage: "checkmark.circle") {
                                VStack(alignment: .leading, spacing: 3) { ForEach(decider.outcome, id: \.self) { Text($0) } }
                            }
                        }
                        MutationError(error: decider.error)
                        ForEach(events, id: \.id) { event in
                            if event.id != events.first?.id { Divider() }
                            OutsideEventRow(event: event, clock: clock, now: now, decider: decider)
                        }
                    }
                }
            }
            ForEach(advice, id: \.vaultID) { vault in
                Callout(tone: .neutralTone, systemImage: "lightbulb") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(OutsideText.advice(vault: vault.vaultName, events: vault.events))
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Leave It as It Is") { dismissed += " \(key(vault.vaultID))" }
                            .controlSize(.small)
                    }
                }
            }
        }
        .confirmationDialog("Bring your versions back?", isPresented: asked, titleVisibility: .visible, presenting: decider.question) { question in
            Button("Bring Mine Back") { Task { await decider.accept(question) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }

    private func key(_ vault: Int64) -> String { "\(node.id.rawValue)/\(vault)" }
    private var advice: [Ws.Sync.Outside.List.Response.OftenItem] {
        let gone = Set(dismissed.split(separator: " ").map(String.init))
        return (list.value?.often ?? []).filter { !gone.contains(key($0.vaultID)) }
    }
    private var asked: Binding<Bool> {
        Binding(get: { decider.question != nil }, set: { if !$0 { decider.question = nil } })
    }
}

private struct OutsideEventRow: View {
    var event: WsModel.OutsideEvent
    var clock: ServerClock
    var now: Date
    var decider: OutsideDecider

    @State private var isOpen = false

    private var isBusy: Bool { decider.running != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(Text(event.vaultName).fontWeight(.medium)) · \([event.provider ?? event.remoteName, event.bucket].compactMap(\.self).joined(separator: " ")) · \(span)")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
            Text(OutsideText.headline(event))
                .font(.bodyText.weight(.semibold))
                .foregroundStyle(OutsideText.isPressing(event) ? StatusTone.warn.color : Color.fg)
            Text(([OutsideText.facts(event)] + OutsideText.missing(event)).joined(separator: "\n"))
                .foregroundStyle(.fgMuted)
            if let jab = OutsideText.jab(event) { Text(jab).foregroundStyle(.fgSubtle) }
            if let deadline = OutsideText.deadline(event, clock: clock, now: now) {
                Label(deadline, systemImage: "clock")
                    .font(.bodyText.weight(.medium))
                    .foregroundStyle(StatusTone.warn.color)
                    .padding(.top, 2)
            }
            buttons
                .padding(.top, 6)
            if !OutsideText.room(event).isEmpty { Text(OutsideText.room(event)).foregroundStyle(.fgMuted).padding(.top, 2) }
            if isOpen { OutsideFileList(event: event, decider: decider).padding(.top, 6) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Changed outside Vaulthalla: \(event.vaultName)")
        #if DEBUG
        .onAppear { if UserDefaults.standard.bool(forKey: "VHDebugOutsideFiles") { isOpen = true } }
        #endif
    }

    private var span: String {
        let from = clock.date(event.startedAt), to = clock.date(event.lastAt)
        let start = from.formatted(date: .abbreviated, time: .shortened)
        if event.lastAt - event.startedAt < 60 { return start }
        return "\(start) to \(to.formatted(date: Calendar.current.isDate(from, inSameDayAs: to) ? .omitted : .abbreviated, time: .shortened))"
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if event.mayDecide {
                Button("Bring Mine Back") { Task { await decider.decide(event.id, .mine) } }
                    .disabled(event.keptFiles == 0)
                Button(event.files == 1 ? "Keep the Change" : "Keep the Changes") { Task { await decider.decide(event.id, .keep) } }
                if event.endsAt != nil, event.canHold {
                    Button("Keep Until I Decide") { Task { await decider.hold(event.id) } }
                }
            }
            Button(isOpen ? "Hide the Files" : event.mayDecide && event.files > 1 ? "Decide One by One" : "Show the Files") { isOpen.toggle() }
                .buttonStyle(.borderless)
            if decider.running == event.id { ProgressView().controlSize(.small) }
        }
        .disabled(isBusy)
    }
}

/// The event's files, a page at a time; what is selected is decided together.
private struct OutsideFileList: View {
    var event: WsModel.OutsideEvent
    var decider: OutsideDecider

    @Environment(NodeQueries.self) private var queries
    @State private var pages = 1
    @State private var selection: Set<Int64> = []
    private static let page: Int64 = 50

    var body: some View {
        let lists = (0..<pages).map {
            queries.query(Ws.Sync.Outside.Files.self, .init(eventID: event.id, offset: .value(Int64($0) * Self.page), limit: .value(Self.page)))
        }
        let files = lists.flatMap { $0.value?.files ?? [] }
        let total = lists.first?.value?.total ?? 0
        let chosen = files.filter { selection.contains($0.id) }
        VStack(alignment: .leading, spacing: 0) {
            if let error = lists.first?.error { InlineProblem(error: error, subject: "the files").padding(12) }
            else if files.isEmpty { ProgressView().controlSize(.small).padding(12) }
            ForEach(files, id: \.id) { file in
                if file.id != files.first?.id { Divider() }
                row(file)
            }
            if !chosen.isEmpty || Int64(files.count) < total {
                Divider()
                HStack(spacing: 8) {
                    Text(chosen.isEmpty ? "\(files.count.formatted()) of \(total.formatted()) files" : "\(chosen.count.formatted()) selected")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                    Spacer()
                    if !chosen.isEmpty {
                        Button("Bring Mine Back") { Task { await decider.decide(event.id, ids: chosen.map(\.id), .mine) } }
                            .disabled(!chosen.contains { $0.state == WsModel.OutsideFiles.File.State.kept })
                        Button(chosen.count == 1 ? "Keep the Change" : "Keep the Changes") {
                            Task { await decider.decide(event.id, ids: chosen.map(\.id), .keep) }
                        }
                    }
                    if Int64(files.count) < total { Button("Show More") { pages += 1 }.buttonStyle(.borderless) }
                }
                .controlSize(.small)
                .disabled(decider.running != nil)
                .padding(10)
            }
        }
        .overlay { RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).strokeBorder(Color.line, lineWidth: 1) }
        .task(id: "\(pages) \(decider.running == nil)") { for list in lists { await list.refresh() } }
        .onChange(of: files.map(\.id)) { _, ids in selection.formIntersection(ids) }
    }

    private func row(_ file: WsModel.OutsideFiles.File) -> some View {
        let path = VaultPath(normalizing: file.path)
        let name = file.path.split(separator: "/").last.map(String.init) ?? file.path
        return HStack(alignment: .top, spacing: 12) {
            if event.mayDecide {
                Toggle("Select \(name)", isOn: Binding(get: { selection.contains(file.id) },
                                                       set: { if $0 { selection.insert(file.id) } else { selection.remove(file.id) } }))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.bodyText.weight(.medium)).foregroundStyle(.fg)
                Text(path.parent.rawValue).foregroundStyle(.fgSubtle)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text("Yours: \(file.mine.map { version($0.bytes, $0.modifiedAt) } ?? "none")")
                Text("In the bucket: \(file.theirs.map { version($0.bytes, $0.modifiedAt) } ?? "deleted")")
                if let note = OutsideText.note(file) { Text(note).foregroundStyle(.fgSubtle).fixedSize(horizontal: false, vertical: true) }
            }
            .foregroundStyle(.fgMuted)
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 6) {
                StatusBadge(label: OutsideText.what(file), tone: file.what == WsModel.OutsideFiles.File.What.deleted ? .warn : .neutralTone)
                if event.mayDecide, OutsideText.canTakeTheBuckets(file) {
                    Button("Use the Bucket’s") { Task { await decider.decide(event.id, ids: [file.id], .theirs) } }
                        .controlSize(.small)
                        .disabled(decider.running != nil)
                }
            }
            .frame(width: 170, alignment: .trailing)
        }
        .font(.secondaryText)
        .padding(10)
        .help(file.path)
    }

    private func version(_ bytes: Int64, _ at: Int64) -> String {
        "\(Format.bytes(bytes)), \(Date(timeIntervalSince1970: Double(at)).formatted(date: .abbreviated, time: .shortened))"
    }
}
