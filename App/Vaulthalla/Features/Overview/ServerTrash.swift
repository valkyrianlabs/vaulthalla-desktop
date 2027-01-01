import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Health › Storage: the server's disk, and beside it what the trash takes of it and of the buckets, never as a part of
/// "used" that nobody names. Each vault's trash can be emptied here, and the server's time and size set.
struct ServerTrashPanel: View {
    var queries: NodeQueries

    private let query: NodeQuery<Ws.Trash.Server.Get>
    @State private var empty: NodeMutation<Ws.Trash.Empty>
    @State private var emptying: WsModel.TrashServer.Vault?
    @State private var settings: WsModel.TrashServer?
    @State private var sort: DataSort?
    @State private var choice: Bool?

    init(queries: NodeQueries) {
        self.queries = queries
        query = queries.query(Ws.Trash.Server.Get.self, .init())
        _empty = State(initialValue: NodeMutation(Ws.Trash.Empty.self, on: queries, invalidating: ["trash", "stats"]))
    }

    var body: some View {
        NamedDisclosure(title: "Disk and trash", summary: summary, isOpen: Binding(get: { isOpen }, set: { choice = $0 })) {
            if let server = query.value?.server {
                Button("Time and Size…") { settings = server }
                    .controlSize(.small)
            }
        } content: {
            switch query.state {
            case .idle, .loading: Placeholder(width: 240).frame(maxWidth: .infinity, minHeight: 90, alignment: .topLeading)
            case .failed(let error): InlineProblem(error: error, subject: "the trash")
            case .loaded(let answer, _): content(answer.server)
            }
        }
        .observing(query, polling: HealthPolling.detail)
        .vaulthallaSheet(isPresented: Binding(get: { settings != nil }, set: { if !$0 { settings = nil } })) {
            if let settings { ServerTrashSettings(server: settings, queries: queries) }
        }
        .serverConfirmation(empty, title: "Empty the trash of “\(emptying?.name ?? "")”?", confirmLabel: "Delete for Good", role: .destructive)
    }

    /// Open from the start while the disk runs low.
    private var isOpen: Bool { choice ?? (query.value?.server.disk?.warning.isEmpty == false) }

    private var summary: String? {
        guard let server = query.value?.server else { return nil }
        return [server.disk.map { "\(Format.bytes($0.freeBytes)) free of \(Format.bytes($0.sizeBytes))" },
                "\(Format.bytes(server.hereBytes)) in the trash"].compactMap(\.self).joined(separator: ", ")
    }

    private func content(_ server: WsModel.TrashServer) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let disk = server.disk, !disk.warning.isEmpty {
                Callout(tone: disk.full ? .danger : .warn) { Text(disk.warning) }
            }
            StatGrid(minimum: 180, uniformHeight: true) {
                StatTile(label: "Used without trash", value: server.disk.map { Format.bytes(max(0, $0.usedBytes - server.hereBytes)) },
                         hint: server.disk.map { "of \(Format.bytes($0.sizeBytes))" })
                StatTile(label: "Trash here", value: Format.bytes(server.hereBytes),
                         hint: server.limitBytes.map { "of at most \(Format.bytes($0))" } ?? "no size limit")
                StatTile(label: "Disk free", value: server.disk.map { Format.bytes($0.freeBytes) }, tone: server.disk?.low == true ? .warn : nil)
                StatTile(label: "Trash in buckets", value: Format.bytes(server.bucketBytes), hint: server.bucketBytes > 0 ? "your provider bills it" : nil)
                StatTile(label: "Files in the trash", value: Format.count(server.files), hint: "kept for \(TrashText.time(server.keepSeconds))")
            }
            MutationError(error: empty.error)
            if !server.vaults.isEmpty {
                DataTable(rows: server.vaults, id: \.vaultID, columns: columns, sort: $sort, selection: .constant(nil))
            }
        }
    }

    private var columns: [DataColumn<WsModel.TrashServer.Vault>] {
        [
            DataColumn("name", "Vault", width: .flexible(min: 130, weight: 1.4), sortKey: { .text($0.name) }) { vault in
                Text(vault.name).fontWeight(.medium).foregroundStyle(.fg)
            },
            DataColumn("files", "Files", width: .flexible(min: 60, weight: 0.6), alignment: .trailing, hideBelow: 520,
                       sortKey: { .number(Double($0.files)) }) { Text(Format.count($0.files)).monospacedDigit().foregroundStyle(.fgMuted) },
            DataColumn("here", "On this server", width: .flexible(min: 100), alignment: .trailing,
                       sortKey: { .number(Double($0.hereBytes)) }) { Text(Format.bytes($0.hereBytes)).monospacedDigit().foregroundStyle(.fg) },
            DataColumn("buckets", "In buckets", width: .flexible(min: 90), alignment: .trailing,
                       sortKey: { .number(Double($0.bucketBytes)) }) { vault in
                Text(vault.bucketBytes > 0 ? Format.bytes(vault.bucketBytes) : "—").monospacedDigit().foregroundStyle(.fgMuted)
            },
            DataColumn("keep", "Kept for", width: .flexible(min: 110), hideBelow: 640) { vault in
                Text(vault.managed ? "as its own server says" : TrashText.time(vault.keepSeconds)).foregroundStyle(.fgMuted)
            },
            DataColumn("empty", "", width: .flexible(min: 80, weight: 0.6), alignment: .trailing) { vault in
                if !vault.managed {
                    Button("Empty…") {
                        emptying = vault
                        Task { await empty.run(.init(vaultID: vault.vaultID, all: true)) }
                    }
                    .controlSize(.small)
                    .disabled(empty.isRunning)
                    .accessibilityLabel("Empty the trash of \(vault.name)")
                }
            },
        ]
    }
}

/// The server's trash.*: it counts at once and for what is in the trash already, so the server says first how much goes.
struct ServerTrashSettings: View {
    var server: WsModel.TrashServer
    @State private var keep: Int64
    @State private var maxSize: String
    @State private var lowSpace: String
    @State private var update: NodeMutation<Ws.Trash.Server.Set>
    @Environment(\.dismiss) private var dismiss

    init(server: WsModel.TrashServer, queries: NodeQueries) {
        self.server = server
        _keep = State(initialValue: server.keepSeconds)
        _maxSize = State(initialValue: server.maxSize)
        _lowSpace = State(initialValue: server.lowSpace)
        _update = State(initialValue: NodeMutation(Ws.Trash.Server.Set.self, on: queries, invalidating: ["trash", "stats", "health"]))
    }

    private var payload: Ws.Trash.Server.Set.Payload? {
        let (size, low) = (maxSize.trimmingCharacters(in: .whitespaces), lowSpace.trimmingCharacters(in: .whitespaces))
        let changed = Ws.Trash.Server.Set.Payload(keep: keep == server.keepSeconds ? nil : .value(TrashText.setting(keep)),
                                                  maxSize: size == server.maxSize ? nil : .value(size),
                                                  lowSpace: low == server.lowSpace ? nil : .value(low))
        return changed == .init() ? nil : changed
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Keep files for", selection: $keep) {
                        ForEach(TrashText.choices(now: server.keepSeconds), id: \.self) { Text(TrashText.choice($0)).tag($0) }
                    }
                } header: {
                    Text("Trash of this server")
                } footer: {
                    SettingFooter(text: "In every vault without a time of its own, on this server and in its buckets. A vault whose sync can replace files keeps them for at least an hour.")
                }
                Section {
                    TextField("Size limit", text: $maxSize, prompt: Text("5%"))
                } footer: {
                    SettingFooter(text: "A share of the disk (5%), a size (200GB) or off, for all vaults together. The oldest files go first, and a larger file isn't kept.")
                }
                Section {
                    TextField("Empty it early when less is free than", text: $lowSpace, prompt: Text("10%"))
                } footer: {
                    SettingFooter(text: "A share of the disk (10%) or a size (50GB)."
                        + (server.disk.map { " \(Format.bytes($0.freeBytes)) of \(Format.bytes($0.sizeBytes)) are free now." } ?? ""))
                }
                MutationError(error: update.error)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            Divider()
            HStack {
                if update.isRunning { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { if let payload { Task { await update.run(payload) } } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(payload == nil)
            }
            .disabled(update.isRunning)
            .padding(16)
        }
        .frame(width: 520, height: 470)
        .serverConfirmation(update, title: "Keep less in the trash?", confirmLabel: "Change", role: .destructive)
        // After the question as well, which answers the mutation itself.
        .onChange(of: update.isRunning) { _, running in
            if !running, case .succeeded = update.phase { dismiss() }
        }
    }
}
