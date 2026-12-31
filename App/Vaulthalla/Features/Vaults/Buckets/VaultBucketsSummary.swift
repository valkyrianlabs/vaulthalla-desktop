import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The vault inspector's Buckets section, for a vault in several: each bucket's state, how far it is and its last sync.
/// Changing them is in Vault Settings.
struct VaultBucketsSummary: View {
    var vaultID: Int64
    var queries: NodeQueries
    var onOpen: () -> Void

    var body: some View {
        let list = queries.query(Ws.Vault.Remote.List.self, .init(vaultID: vaultID))
        let isMoving = list.value?.remotes.contains { $0.bucketState.isMoving } ?? false
        VStack(alignment: .leading, spacing: 10) {
            InlineQuery(query: list, subject: "this vault's buckets") { answer in
                ForEach(answer.remotes, id: \.id) { row($0) }
            }
            Button("Manage Buckets…", action: onOpen)
                .controlSize(.small)
        }
        .task(id: isMoving) { await list.observe(polling: isMoving ? .seconds(5) : .seconds(30)) }
    }

    private func row(_ bucket: VaultBucket) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(bucket.providerName ?? bucket.name)
                    .foregroundStyle(.fg)
                    .lineLimit(1)
                Spacer(minLength: 4)
                StatusBadge(label: bucket.bucketState.label, tone: bucket.bucketState.tone)
            }
            Text(bucket.bucket)
                .font(.secondaryCode)
                .foregroundStyle(.fgSubtle)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(bucket.bucket)
            if let filling = BucketFilling(bucket, syncEnabled: nil) {
                ProgressView(value: filling.share)
                    .progressViewStyle(.linear)
                    .tint(bucket.bucketState == .paused ? StatusTone.warn.color : Color.accentFill)
                    .accessibilityLabel("How much of the vault it holds")
                    .accessibilityValue(filling.percent)
                Text("\(filling.percent) · \(filling.headline)")
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let limit = BucketAccessLimit(bucket, vaultID: vaultID, several: true) {
                Label(limit.title, systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.secondaryText)
                    .foregroundStyle(StatusTone.warn.color)
            }
            HStack(spacing: 4) {
                Text("Last sync:")
                BucketSyncText(sync: bucket.lastSync)
            }
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
            if let problem = bucket.syncProblem {
                Text(problem)
                    .font(.secondaryText)
                    .foregroundStyle(StatusTone.danger.color)
                    .lineLimit(3)
                    .help(problem)
            }
        }
        .font(.bodyText)
    }
}
