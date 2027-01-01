import Observation
import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Files' trash of one vault: deleted and replaced files, how long each still waits, Restore and Delete for Good. The
/// server decides everything (`trash.list`, `trash.restore`, `trash.empty`); what may be seen is what the account may
/// see in the vault.
struct TrashSheet: View {
    var vaultName: String
    @State private var trash: VaultTrash

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<Int64> = []

    init(vaultID: Int64, vaultName: String, queries: NodeQueries) {
        self.vaultName = vaultName
        _trash = State(initialValue: VaultTrash(vaultID: vaultID, queries: queries))
    }

    private var isManaged: Bool { trash.listing?.keep.managedBy != nil }
    private var chosen: [WsModel.TrashItem] { trash.items.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Trash of “\(vaultName)”")
                    .font(.groupTitle)
                Text(trash.listing.map { TrashText.about($0.keep) } ?? "Deleted and replaced files, until their time is over.")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !trash.outcome.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(trash.outcome.prefix(6), id: \.self) { Text($0) }
                    if trash.outcome.count > 6 { Text("and \(trash.outcome.count - 6) more") }
                }
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
            MutationError(error: trash.error)
                .padding(.horizontal, 20)
            Divider()
            buttons
                .padding(16)
        }
        .sheetFrame(width: 680, height: 540)
        .task { await trash.load() }
        .serverConfirmation(trash.empty, title: chosen.isEmpty ? "Empty the trash?" : "Delete \(TrashText.files(Int64(chosen.count))) for good?",
                            confirmLabel: "Delete for Good", role: .destructive)
        // After the question as well, which answers the mutation itself.
        .onChange(of: trash.empty.isRunning) { _, running in
            if !running { Task { await trash.settleEmpty() } }
        }
        .onChange(of: trash.items.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .interactiveDismissDisabled(trash.isBusy)
    }

    @ViewBuilder
    private var content: some View {
        if let problem = trash.loadError, trash.listing == nil {
            VStack(spacing: 12) {
                InlineProblem(error: problem, subject: "this vault's trash")
                Button("Try Again") { Task { await trash.load() } }
            }
        } else if trash.listing == nil {
            ProgressView("Loading the trash…")
                .controlSize(.small)
        } else if trash.items.isEmpty {
            EmptyState("The trash is empty", systemImage: "trash", message: "Deleted and replaced files show up here.")
        } else {
            List(selection: $selection) {
                ForEach(trash.items, id: \.id) { item in
                    TrashRow(item: item, canRestore: !isManaged && !trash.isBusy) { inPlace in
                        Task { await trash.restore([item.id], inPlace: inPlace) }
                    }
                }
                if trash.next != nil {
                    Button("Show More") { Task { await trash.loadMore() } }
                        .disabled(trash.isBusy)
                }
            }
            .scrollContentBackground(.hidden)
            .vaulthallaSelection(selection)
        }
    }

    private var buttons: some View {
        HStack {
            if let listing = trash.listing, !trash.items.isEmpty {
                Text(chosen.isEmpty ? "\(TrashText.files(listing.files)) · \(Format.bytes(listing.bytes))"
                     : "\(chosen.count) selected · \(Format.bytes(chosen.reduce(0) { $0 + $1.sizeBytes }))")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .monospacedDigit()
            }
            if trash.isBusy { ProgressView().controlSize(.small) }
            Spacer()
            if !isManaged, !trash.items.isEmpty {
                Button(chosen.isEmpty ? "Empty Trash…" : "Delete for Good…", role: .destructive) {
                    Task { await trash.delete(chosen.isEmpty ? nil : chosen.map(\.id)) }
                }
                .disabled(trash.isBusy || chosen.count > VaultTrash.most)
                if !chosen.isEmpty {
                    Button("Restore") { Task { await trash.restore(chosen.map(\.id)) } }
                        .disabled(trash.isBusy)
                }
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
    }
}

private struct TrashRow: View {
    var item: WsModel.TrashItem
    var canRestore: Bool
    /// true: into the file it was the content of.
    var restore: (_ inPlace: Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "doc")
                .foregroundStyle(.accentText)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.bodyText.weight(.medium))
                    .foregroundStyle(Color.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("In \(VaultPath(normalizing: item.path).parent.rawValue)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text([TrashText.cause(item), Format.date(iso: item.trashedAt).map { Format.relative($0) }].compactMap(\.self)
                    .joined(separator: " ") + " · " + Format.bytes(item.sizeBytes))
                ForEach(TrashText.notes(item), id: \.self) { note in
                    Text(note)
                        .foregroundStyle(.fgMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
            .help(item.path)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                if item.undecided == true {
                    StatusBadge(label: "You decide", tone: .info)
                        .help("Changed outside Vaulthalla: it waits until somebody decides on the Sync page.")
                } else if let left = TrashText.left(item.secondsLeft) {
                    StatusBadge(label: left, tone: (item.secondsLeft ?? 0) < 3600 ? .warn : .neutralTone)
                }
                if canRestore {
                    if TrashText.canPutBack(item) {
                        Button("Put Back") { restore(true) }
                            .controlSize(.small)
                        Button("Restore Beside It") { restore(false) }
                            .controlSize(.small)
                    } else {
                        Button("Restore") { restore(false) }
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, 5)
    }
}

/// The list as loaded so far, and what was done with it.
@Observable
final class VaultTrash {
    private(set) var listing: WsModel.TrashListing?
    private(set) var items: [WsModel.TrashItem] = []
    private(set) var next: Int64?
    private(set) var loadError: WsError?
    private(set) var outcome: [String] = []
    private(set) var isRestoring = false
    private(set) var restoreError: WsError?
    let empty: NodeMutation<Ws.Trash.Empty>

    @ObservationIgnored private let vaultID: Int64
    @ObservationIgnored private let queries: NodeQueries
    /// The server takes this many ids at once.
    static let most = 1000

    init(vaultID: Int64, queries: NodeQueries) {
        self.vaultID = vaultID
        self.queries = queries
        empty = NodeMutation(Ws.Trash.Empty.self, on: queries, invalidating: ["trash"])
    }

    var isBusy: Bool { isRestoring || empty.isRunning }
    var error: WsError? { restoreError ?? empty.error }

    func load() async {
        let query = queries.query(Ws.Trash.List.self, .init(vaultID: vaultID))
        await query.refresh()
        guard let answer = query.value?.trash, query.refreshError == nil else {
            loadError = query.error ?? query.refreshError
            return
        }
        loadError = nil
        listing = answer
        items = answer.items
        next = answer.next
    }

    func loadMore() async {
        guard let next else { return }
        let query = queries.query(Ws.Trash.List.self, .init(vaultID: vaultID, before: .value(next)))
        await query.refresh()
        guard let answer = query.value?.trash, query.refreshError == nil, self.next == next else { return }
        items += answer.items
        self.next = answer.next
    }

    func restore(_ ids: [Int64], inPlace: Bool = false) async {
        isRestoring = true
        restoreError = nil
        outcome = []
        var files: [WsModel.TrashRestoreResult.File] = []
        var left = ids
        while !left.isEmpty {
            let result = await queries.perform(Ws.Trash.Restore.self, .init(
                vaultID: vaultID, ids: Array(left.prefix(Self.most)), inPlace: inPlace ? true : nil),
                                               invalidating: ["fs.dir", "fs.list", "trash"])
            guard case .success(let answer) = result else {
                if case .failure(let error) = result { restoreError = error }
                break
            }
            files += answer.result.files
            // What the server didn't get to in one call, then the rest.
            let rest = answer.result.left + left.dropFirst(Self.most)
            if rest.count >= left.count { break }
            left = rest
        }
        outcome = TrashText.outcome(files)
        isRestoring = false
        await load()
    }

    /// nil: everything this account may delete. The server asks first (``NodeMutation/confirmation``).
    func delete(_ ids: [Int64]?) async {
        restoreError = nil
        outcome = []
        await empty.run(.init(vaultID: vaultID, ids: ids, all: ids == nil ? true : nil))
    }

    func settleEmpty() async {
        guard case .succeeded(let answer) = empty.phase else { return }
        outcome = ["Deleted \(TrashText.files(answer.result.files)) for good."]
        if answer.result.kept > 0 { outcome.append("\(TrashText.files(answer.result.kept)) stayed: your role can't delete them.") }
        empty.reset()
        await load()
    }
}
