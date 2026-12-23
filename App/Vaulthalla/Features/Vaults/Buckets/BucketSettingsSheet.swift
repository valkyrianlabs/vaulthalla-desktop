import SwiftUI
import VHContract
import VHCore
import VHNodes

/// One of several buckets: the storage tier of new files, and when files are read from it (`vault.remote.set`). Needs
/// no approval, and moves nothing that is already there.
struct BucketSettingsSheet: View {
    var vault: WsModel.Vault
    var bucket: VaultBucket
    var node: Node
    var provider: String?
    var onOpen: (BucketRefusal.Place) -> Void

    private let queries: NodeQueries
    @State private var draft: BucketSettingsDraft
    @State private var save: NodeMutation<Ws.Vault.Remote.Set>
    @Environment(\.dismiss) private var dismiss

    init(vault: WsModel.Vault, bucket: VaultBucket, node: Node, queries: NodeQueries, provider: String?,
         onOpen: @escaping (BucketRefusal.Place) -> Void) {
        self.vault = vault
        self.bucket = bucket
        self.node = node
        self.queries = queries
        self.provider = provider
        self.onOpen = onOpen
        _draft = State(initialValue: BucketSettingsDraft(bucket))
        _save = State(initialValue: NodeMutation(Ws.Vault.Remote.Set.self, on: queries))
    }

    var body: some View {
        let payload = draft.payload(saved: bucket, vaultID: vault.id)
        MirrorActionSheet(systemImage: "gearshape", title: "Settings of \(bucket.bucket)") {
            if let tiers = BucketTier.choices(provider: provider) {
                MirrorField(label: "Storage tier of new files", hint: tierHint) {
                    Picker("Storage tier of new files", selection: $draft.storageTier) {
                        ForEach(tiers) { Text($0.title).tag($0.id) }
                        if !tiers.contains(where: { $0.id == draft.storageTier }) {
                            Text(draft.storageTier).tag(draft.storageTier)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                }
            }
            MirrorField(label: "Read from this bucket",
                        hint: "For files that aren't on the server. By price reads where the provider charges least for a download. If one bucket fails, the next is used.") {
                Picker("Read from this bucket", selection: $draft.readOrder) {
                    ForEach(BucketReadOrder.choices(current: BucketReadOrder(bucket.readRank)), id: \.self) {
                        Text($0.label).tag($0)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320, alignment: .leading)
            }
            BucketFailureView(failure: save.error.map { .refused($0) }, vaultID: vault.id, node: node) { place in
                dismiss()
                onOpen(place)
            }
        } buttons: {
            MirrorCloseButton(label: "Cancel", disabled: save.isRunning)
            Button("Save") {
                guard let payload else { return }
                Task {
                    if await save.run(payload) != nil {
                        queries.refreshBuckets()
                        dismiss()
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(payload == nil || save.isRunning)
        }
        .interactiveDismissDisabled(save.isRunning)
    }

    private var tierHint: String {
        ["Files already in the bucket keep theirs.", BucketTier.hint(draft.storageTier, provider: provider)]
            .compactMap(\.self).joined(separator: " ")
    }
}
