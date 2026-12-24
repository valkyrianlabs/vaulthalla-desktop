import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// Taking one of several buckets out of a vault: the server's report first (`vault.remote.remove` without `confirm`:
/// it changes nothing and asks no bucket), the choices it offers, then the vault's name typed and an approval on this
/// Mac. Also how a removal that stopped is taken up again, from what was chosen then.
struct RemoveBucketSheet: View {
    var vault: WsModel.Vault
    var bucket: VaultBucket
    var node: Node
    var queries: NodeQueries
    var onOpen: (BucketRefusal.Place) -> Void

    @State private var choices: BucketRemovalChoices
    @State private var report: BucketRemovalReport?
    @State private var reportError: WsError?
    @State private var typed = ""
    @State private var failure: BucketFailure?
    @State private var isRemoving = false
    /// Counts the reports asked for after a refusal: what it said may have changed.
    @State private var round = 0

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    init(vault: WsModel.Vault, bucket: VaultBucket, node: Node, queries: NodeQueries,
         choices: BucketRemovalChoices = .init(), onOpen: @escaping (BucketRefusal.Place) -> Void) {
        self.vault = vault
        self.bucket = bucket
        self.node = node
        self.queries = queries
        self.onOpen = onOpen
        _choices = State(initialValue: choices)
    }

    private struct Question: Hashable {
        var choices: BucketRemovalChoices
        var round: Int
    }

    /// The report answers the choices as they are now, and the server found nothing in the way.
    private var isPossible: Bool { reportError == nil && report?.choices == choices && report?.isPossible == true }

    var body: some View {
        MirrorActionSheet(destructive: true, systemImage: "externaldrive.badge.minus",
                          title: "Remove \(bucket.bucket) from “\(vault.name)”?", description: BucketRemovalText.sheet) {
            BucketSheetScroll {
                if let report {
                    BucketRemovalReportView(report: report, choices: $choices, isCurrent: report.choices == choices)
                        .disabled(isRemoving)
                } else if reportError == nil {
                    ProgressView("Asking \(node.displayName) what removing it means…")
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, minHeight: 80)
                }
                if let reportError {
                    BucketFailureView(failure: .refused(reportError), vaultID: vault.id, node: node, onOpen: leave)
                }
                if isPossible {
                    Text(BucketRemovalText.billing)
                        .font(.callout)
                        .foregroundStyle(.fgMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    MirrorTypedName(label: "Type “\(vault.name)” to confirm", name: vault.name, text: $typed)
                        .disabled(isRemoving)
                }
                BucketFailureView(failure: failure, vaultID: vault.id, node: node, onOpen: leave)
            }
        } buttons: {
            MirrorCloseButton(label: "Cancel", disabled: isRemoving)
            MirrorActionButton(label: "Remove Bucket", destructive: true, running: isRemoving,
                               enabled: isPossible && typed == vault.name) { Task { await remove() } }
        }
        .task(id: Question(choices: choices, round: round)) { await ask() }
        .interactiveDismissDisabled(isRemoving)
    }

    private func leave(to place: BucketRefusal.Place) {
        dismiss()
        onOpen(place)
    }

    private func ask() async {
        let asked = choices
        let result = await queries.perform(Ws.Vault.Remote.Remove.self,
                                           asked.reportPayload(vaultID: vault.id, bucketID: bucket.id))
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let answer):
            report = BucketRemovalReport(answer, choices: asked, isPaused: bucket.bucketState == .paused)
            reportError = nil
        case .needsConfirmation(let request): reportError = .error(request.message)
        case .failure(let error): reportError = error
        }
    }

    private func remove() async {
        guard isPossible, typed == vault.name else { return }
        isRemoving = true
        failure = nil
        defer { isRemoving = false }
        var payload = choices.reportPayload(vaultID: vault.id, bucketID: bucket.id)
        payload.confirm = .value(typed)
        let result = await model.bucketCommand(on: node, vaultID: vault.id) {
            await $0.remove(payload, signer: $1, context: $2)
        }
        queries.refreshBuckets()
        switch result {
        case .success: dismiss()
        case .failure(let error):
            failure = error.failure
            if case .refused = error.failure { round += 1 }
        }
    }
}

/// The server's report: what the bucket holds, the choices it offers and what is in the way.
struct BucketRemovalReportView: View {
    var report: BucketRemovalReport
    @Binding var choices: BucketRemovalChoices
    /// False while a newer choice is being asked about.
    var isCurrent = true

    var body: some View {
        DefinitionList(items: [("In this bucket", report.heldText)]
                       + (report.thenOnlyOnServer.map { [("Then only on the server", $0)] } ?? []), termWidth: 160)

        if let offer = report.fetchOffer {
            Toggle(isOn: $choices.fetchFirst) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(offer)
                    Text(fetchCost)
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
        }
        if let offer = report.archivedOffer {
            Toggle(isOn: $choices.archivedOk) {
                Text(offer).fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
        }
        if isCurrent {
            ForEach(report.problems) { problem in
                Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                    Text(problem.title).fontWeight(.semibold)
                    if !problem.advice.isEmpty {
                        Text(problem.advice).foregroundStyle(.fgMuted)
                    }
                    BucketPaths(paths: problem.paths, more: problem.more)
                }
            }
        } else {
            ProgressView("Checking again…").controlSize(.small)
        }
    }

    private var fetchCost: String {
        guard let cost = report.fetchCost else {
            return "The provider bills that. The cost isn't known\(report.unpricedReason.map { " (\($0))" } ?? "")."
        }
        return "The provider bills that: \(BucketPrice.text(cost, report.currency))."
    }
}

/// Ending what is unfinished before the vault switched (`vault.remote.abort`), with the vault's name typed and an
/// approval on this Mac: a removal, so the vault keeps the bucket, or the move to a first bucket.
struct EndBucketOperationSheet: View {
    var vault: WsModel.Vault
    var operation: BucketOperation
    var node: Node
    var queries: NodeQueries
    var onOpen: (BucketRefusal.Place) -> Void

    @State private var typed = ""
    @State private var failure: BucketFailure?
    @State private var isRunning = false

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var isMove: Bool { operation.kind == .attach }

    var body: some View {
        MirrorActionSheet(destructive: isMove, systemImage: "arrow.uturn.backward",
                          title: isMove ? "Stop adding \(operation.bucket)?" : "Keep \(operation.bucket)?",
                          description: isMove ? AttachStopText.sheet
                              : "The vault keeps the bucket and syncs with it again. Files fetched so far stay on the server.") {
            if isMove, let billing = AttachStopText.billing(operation) {
                Callout(tone: .warn, systemImage: "exclamationmark.triangle") { Text(billing) }
            }
            MirrorTypedName(label: "Type “\(vault.name)” to confirm", name: vault.name, text: $typed)
                .disabled(isRunning)
            BucketFailureView(failure: failure, vaultID: vault.id, node: node) { place in
                dismiss()
                onOpen(place)
            }
        } buttons: {
            MirrorCloseButton(label: "Cancel", disabled: isRunning)
            MirrorActionButton(label: isMove ? "Stop and Delete Uploads" : "Keep the Bucket", destructive: isMove,
                               running: isRunning, enabled: typed == vault.name) {
                Task { await end() }
            }
        }
        .interactiveDismissDisabled(isRunning)
    }

    private func end() async {
        guard typed == vault.name else { return }
        isRunning = true
        failure = nil
        defer { isRunning = false }
        let confirm = typed
        let result = await model.bucketCommand(on: node, vaultID: vault.id) {
            await $0.abort(confirm: confirm, signer: $1, context: $2)
        }
        queries.refreshBuckets()
        switch result {
        case .success: dismiss()
        case .failure(let error): failure = error.failure
        }
    }
}

#if DEBUG
#Preview("Remove a bucket (preview data)") {
    VaultBucketsPreviewData.sheet(.filling) { vault, buckets, node, queries in
        RemoveBucketSheet(vault: vault, bucket: buckets[buckets.count - 1], node: node, queries: queries,
                          onOpen: { _ in })
    }
}

#Preview("Keep a bucket (preview data)") {
    VaultBucketsPreviewData.sheet(.stopped) { vault, _, node, queries in
        if let operation = VaultBucketsPreviewData.operation(vault, .stopped) {
            EndBucketOperationSheet(vault: vault, operation: operation, node: node, queries: queries, onOpen: { _ in })
        }
    }
}

#Preview("Stop adding the first bucket (preview data)") {
    VaultBucketsPreviewData.sheet(.moving) { vault, _, node, queries in
        if let operation = VaultBucketsPreviewData.operation(vault, .moving) {
            EndBucketOperationSheet(vault: vault, operation: operation, node: node, queries: queries, onOpen: { _ in })
        }
    }
}
#endif
